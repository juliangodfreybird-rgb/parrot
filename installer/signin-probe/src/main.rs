use std::{
    env,
    fs::{File, Metadata, OpenOptions},
    io::{self, IsTerminal, Seek, Write},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    },
    path::Path,
    process::{Command, ExitCode, Stdio},
    sync::{
        Mutex,
        atomic::{AtomicBool, Ordering},
    },
};

use isideload::{
    SideloadError,
    anisette::{AnisetteClientInfo, AnisetteData, AnisetteDataResponse, AnisetteProvider},
    auth::{
        apple_account::{AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse},
        grandslam::GrandSlam,
    },
    dev::{developer_session::DeveloperSession, teams::TeamsApi},
};
use reqwest::header::HeaderValue;
use rootcause::prelude::*;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

#[derive(Clone, Copy, Debug)]
enum Failure {
    AnisetteUnavailable,
    AppleRejectedCredentials,
    TwoFactorFailed,
    AccountAgreementNeeded,
    Network,
    Other,
}

impl std::fmt::Display for Failure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            Self::AnisetteUnavailable => "anisette_unavailable — Rebuild the probe and its sibling helper together in a trusted, non-shared directory.",
            Self::AppleRejectedCredentials => "apple_rejected_credentials — Check your Apple ID and password.",
            Self::TwoFactorFailed => "two_factor_failed — Check your verification code or try another trusted method.",
            Self::AccountAgreementNeeded => "account_agreement_needed — Review pending agreements in your Apple Developer account.",
            Self::Network => "network — Check your connection and try again when Apple’s services are reachable.",
            Self::Other => "other — The probe could not complete. Check your terminal and Apple account status.",
        })
    }
}

impl std::error::Error for Failure {}

fn trusted_metadata(metadata: &Metadata) -> bool {
    // SAFETY: geteuid has no arguments or preconditions.
    let uid = unsafe { libc::geteuid() };
    (metadata.uid() == 0 || metadata.uid() == uid) && metadata.mode() & 0o022 == 0
}

fn verified_helper() -> io::Result<tempfile::TempDir> {
    let rejected = || io::Error::other("Untrusted anisette helper");
    let expected = option_env!("PARROT_ANISETTE_SHA256").ok_or_else(rejected)?;
    let path = env::current_exe()?.with_file_name("parrot-anisette");
    if path.canonicalize()? != path {
        return Err(rejected());
    }
    let directory = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW_ANY)
        .open(path.parent().ok_or_else(rejected)?)?;
    if !trusted_metadata(&directory.metadata()?) {
        return Err(rejected());
    }

    // SAFETY: the directory descriptor and NUL-terminated filename are valid.
    let fd = unsafe {
        libc::openat(
            directory.as_raw_fd(),
            c"parrot-anisette".as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: openat returned a new descriptor owned by this function.
    let mut source = unsafe { File::from_raw_fd(fd) };
    let metadata = source.metadata()?;
    if !metadata.is_file() || !trusted_metadata(&metadata) {
        return Err(rejected());
    }

    // Use the system temporary directory independently of TMPDIR. Only this
    // user can reach the private copy, and the original path is never executed.
    let private = tempfile::Builder::new()
        .prefix("parrot-anisette-")
        .permissions(std::fs::Permissions::from_mode(0o700))
        .tempdir_in("/private/tmp")?;
    let mut copy = OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(private.path().join("parrot-anisette"))?;
    io::copy(&mut source, &mut copy)?;
    copy.rewind()?;
    let mut digest = Sha256::new();
    io::copy(&mut copy, &mut digest)?;
    if format!("{:x}", digest.finalize()) != expected {
        return Err(rejected());
    }
    copy.set_permissions(std::fs::Permissions::from_mode(0o500))?;
    drop(copy);
    Ok(private)
}

#[derive(Deserialize)]
struct LocalHeaders {
    #[serde(rename = "X-Apple-I-MD")]
    otp: Zeroizing<String>,
    #[serde(rename = "X-Apple-I-MD-M")]
    machine_id: Zeroizing<String>,
    #[serde(rename = "X-Apple-I-MD-RINFO")]
    routing_info: Zeroizing<String>,
    #[serde(rename = "X-Apple-I-MD-LU")]
    local_user_id: Zeroizing<String>,
    #[serde(rename = "X-Mme-Device-Id")]
    device_id: Zeroizing<String>,
    #[serde(rename = "X-Mme-Client-Info")]
    client_info: Zeroizing<String>,
    #[serde(rename = "User-Agent")]
    user_agent: Zeroizing<String>,
}

impl LocalHeaders {
    fn read(helper: &Path) -> Result<Self, Failure> {
        let output = Command::new(helper)
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
            .map_err(|_| Failure::AnisetteUnavailable)?;
        let stdout = Zeroizing::new(output.stdout);
        if !output.status.success() {
            return Err(Failure::AnisetteUnavailable);
        }

        let headers: Self =
            serde_json::from_slice(&stdout).map_err(|_| Failure::AnisetteUnavailable)?;
        for value in [
            &headers.otp,
            &headers.machine_id,
            &headers.routing_info,
            &headers.local_user_id,
            &headers.device_id,
            &headers.client_info,
            &headers.user_agent,
        ] {
            if value.trim().is_empty() || HeaderValue::from_str(value).is_err() {
                return Err(Failure::AnisetteUnavailable);
            }
        }
        Ok(headers)
    }

    fn same_identity(&self, other: &Self) -> bool {
        self.machine_id == other.machine_id
            && self.device_id == other.device_id
            && self.local_user_id == other.local_user_id
            && self.client_info == other.client_info
            && self.user_agent == other.user_agent
            && self.routing_info == other.routing_info
    }

    fn into_data(mut self) -> AnisetteData {
        AnisetteData::from_local_headers(
            std::mem::take(&mut *self.machine_id),
            std::mem::take(&mut *self.otp),
            std::mem::take(&mut *self.routing_info),
            std::mem::take(&mut *self.client_info),
            std::mem::take(&mut *self.device_id),
            std::mem::take(&mut *self.local_user_id),
        )
    }
}

struct LocalAnisette {
    helper: tempfile::TempDir,
    client: AnisetteClientInfo,
    identity: LocalHeaders,
    first: Mutex<Option<AnisetteData>>,
}

impl LocalAnisette {
    fn new() -> Result<Self, Failure> {
        let helper = verified_helper().map_err(|_| Failure::AnisetteUnavailable)?;
        let mut identity = LocalHeaders::read(&helper.path().join("parrot-anisette"))?;
        let client = AnisetteClientInfo {
            client_info: (*identity.client_info).clone(),
            user_agent: (*identity.user_agent).clone(),
        };
        let first = AnisetteData::from_local_headers(
            (*identity.machine_id).clone(),
            std::mem::take(&mut *identity.otp),
            (*identity.routing_info).clone(),
            (*identity.client_info).clone(),
            (*identity.device_id).clone(),
            (*identity.local_user_id).clone(),
        );
        Ok(Self {
            helper,
            client,
            identity,
            first: Mutex::new(Some(first)),
        })
    }
}

#[async_trait::async_trait]
impl AnisetteProvider for LocalAnisette {
    async fn get_anisette_data(&self) -> Result<AnisetteDataResponse, Report> {
        let first = self
            .first
            .lock()
            .map_err(|_| report!(Failure::AnisetteUnavailable))?
            .take();
        if let Some(data) = first {
            if !data.needs_refresh() {
                return Ok(AnisetteDataResponse::Data(data));
            }
        }
        let headers = LocalHeaders::read(&self.helper.path().join("parrot-anisette"))
            .map_err(|failure| report!(failure))?;
        if !self.identity.same_identity(&headers) {
            bail!(Failure::AnisetteUnavailable);
        }
        Ok(AnisetteDataResponse::Data(headers.into_data()))
    }

    async fn get_client_info(&self) -> Result<AnisetteClientInfo, Report> {
        Ok(self.client.clone())
    }

    async fn provision(&mut self, _: &std::sync::Arc<GrandSlam>, _: bool) -> Result<(), Report> {
        bail!(Failure::AnisetteUnavailable);
    }

    async fn resync(&self, _: &str) -> Result<AnisetteDataResponse, Report> {
        bail!(Failure::AnisetteUnavailable);
    }
}

fn prompt_two_factor(params: TwoFactorCallbackParams) -> io::Result<TwoFactorCallbackResponse> {
    use TwoFactorCallbackResponse::*;

    if params.last_error.is_some() {
        eprintln!("Apple could not verify the previous attempt.");
    }
    if !params.unknown {
        let destination = if params.sms {
            "trusted phone"
        } else {
            "trusted device"
        };
        eprintln!("Enter the six-digit code sent to your {destination}, or r to resend.");
    }
    eprintln!("Enter d to request a trusted-device code, or q to quit.");
    for (index, number) in params.numbers.iter().enumerate() {
        let choice = index + 1;
        let suffix = &number.last_two_digits;
        if suffix.len() == 2 && suffix.bytes().all(|byte| byte.is_ascii_digit()) {
            eprintln!("Enter s{choice} to send an SMS to the number ending in {suffix}.");
        } else {
            eprintln!("Enter s{choice} to send an SMS to trusted number {choice}.");
        }
    }

    loop {
        let input = Zeroizing::new(rpassword::prompt_password("Verification choice: ")?);
        let choice = input.trim();
        match choice {
            "" | "q" => return Ok(Abort),
            "d" => return Ok(SendToDevices),
            "r" if !params.unknown => return Ok(ResendCode),
            _ => {}
        }
        if let Some(index) = choice
            .strip_prefix('s')
            .and_then(|number| number.parse::<usize>().ok())
            .and_then(|number| number.checked_sub(1))
        {
            if let Some(number) = params.numbers.get(index) {
                return Ok(SendSms(number.id));
            }
        }
        if !params.unknown && choice.len() == 6 && choice.bytes().all(|byte| byte.is_ascii_digit())
        {
            return Ok(SubmitCode(choice.to_owned()));
        }
        eprintln!("Enter a listed choice or a six-digit code when requested.");
    }
}

fn classify(report: Report, during_login: bool, challenged: bool) -> Failure {
    let mut two_factor = challenged;
    let mut sms_send_failed = false;
    for cause in report.iter_reports() {
        if let Some(context) = cause.downcast_current_context::<&'static str>() {
            two_factor |= context.contains("2FA");
            // This pinned upstream context wraps only send_sms_2fa.
            sms_send_failed |= *context == "Failed to complete SMS 2FA";
        }
        if let Some(failure) = cause.downcast_current_context::<Failure>() {
            return *failure;
        }
        if let Some(error) = cause.downcast_current_context::<SideloadError>() {
            let message = match error {
                SideloadError::AuthWithMessage(_, message)
                | SideloadError::DeveloperError(_, message) => message.to_ascii_lowercase(),
                _ => continue,
            };
            if message.contains("agreement") || message.contains("terms and conditions") {
                return Failure::AccountAgreementNeeded;
            }
            match error {
                SideloadError::AuthWithMessage(-20101 | -22406, _)
                    if during_login && !two_factor =>
                {
                    return Failure::AppleRejectedCredentials;
                }
                SideloadError::AuthWithMessage(-21669, _) if during_login => {
                    return Failure::TwoFactorFailed;
                }
                _ => {}
            }
        }
        let transport = cause
            .downcast_current_context::<reqwest::Error>()
            .or_else(
                || match cause.downcast_current_context::<reqwest_middleware::Error>() {
                    Some(reqwest_middleware::Error::Reqwest(error)) => Some(error),
                    _ => None,
                },
            );
        if let Some(error) = transport {
            if error.is_connect()
                || error.is_timeout()
                || error.is_body()
                || error
                    .status()
                    .is_some_and(|status| status.is_server_error() || status.as_u16() == 429)
            {
                return Failure::Network;
            }
        }
    }
    if sms_send_failed {
        Failure::Network
    } else if during_login && two_factor {
        Failure::TwoFactorFailed
    } else {
        Failure::Other
    }
}

fn safe_team_field(value: Option<&str>, email: &str, ids: &[&str]) -> String {
    let Some(value) = value else {
        return "Unknown".into();
    };
    let mut value = Zeroizing::new(
        value
            .chars()
            .filter(|character| !character.is_control())
            .collect::<String>(),
    );
    let lower = Zeroizing::new(value.to_ascii_lowercase());
    if lower.contains(email)
        || ids
            .iter()
            .any(|id| !id.is_empty() && lower.contains(&id.to_ascii_lowercase()))
        || value.contains('@')
    {
        return "[redacted]".into();
    }
    std::mem::take(&mut *value)
}

fn masked_team_id(id: &str) -> String {
    if id.len() <= 4 || !id.bytes().all(|byte| byte.is_ascii_alphanumeric()) {
        return "…".into();
    }
    format!("{}…{}", &id[..2], &id[id.len() - 2..])
}

async fn run() -> Result<(), Failure> {
    rustls::crypto::ring::default_provider()
        .install_default()
        .map_err(|_| Failure::Other)?;
    let provider = LocalAnisette::new()?;

    let email_input = if io::stdin().is_terminal() {
        rpassword::prompt_password("Apple ID: ").map_err(|_| Failure::Other)?
    } else {
        eprint!("Apple ID: ");
        io::stderr().flush().map_err(|_| Failure::Other)?;
        let mut input = Zeroizing::new(String::new());
        io::stdin()
            .read_line(&mut input)
            .map_err(|_| Failure::Other)?;
        std::mem::take(&mut *input)
    };
    let email = Zeroizing::new(email_input);
    let address = email.trim();
    if address.is_empty() {
        return Err(Failure::Other);
    }

    let password =
        Zeroizing::new(rpassword::prompt_password("Password: ").map_err(|_| Failure::Other)?);
    if password.is_empty() {
        return Err(Failure::Other);
    }

    let challenged = AtomicBool::new(false);
    let login = AppleAccount::builder(address)
        .anisette_provider(provider)
        .err_429_retries(Some(0))
        .login(&password, |params| {
            challenged.store(true, Ordering::Relaxed);
            std::future::ready(
                prompt_two_factor(params)
                    .map_err(|_| report!(Failure::TwoFactorFailed).into_dynamic()),
            )
        })
        .await;
    drop(password);
    let redaction_email = Zeroizing::new(address.to_ascii_lowercase());
    drop(email);
    let mut account =
        login.map_err(|error| classify(error, true, challenged.load(Ordering::Relaxed)))?;
    let mut session = DeveloperSession::from_account(&mut account)
        .await
        .map_err(|error| classify(error, false, false))?;
    let teams = session
        .list_teams()
        .await
        .map_err(|error| classify(error, false, false))?;
    let ids: Vec<_> = teams.iter().map(|team| team.team_id.as_str()).collect();

    let mut stdout = io::stdout().lock();
    writeln!(stdout, "Team name\tType\tTeam ID").map_err(|_| Failure::Other)?;
    for team in &teams {
        writeln!(
            stdout,
            "{}\t{}\t{}",
            safe_team_field(team.name.as_deref(), &redaction_email, &ids),
            safe_team_field(team.r#type.as_deref(), &redaction_email, &ids),
            masked_team_id(&team.team_id),
        )
        .map_err(|_| Failure::Other)?;
    }
    stdout.flush().map_err(|_| Failure::Other)
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    // Keep dependency panic messages out of diagnostics, even with RUST_BACKTRACE set.
    std::panic::set_hook(Box::new(|_| eprintln!("{}", Failure::Other)));
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(failure) => {
            eprintln!("{failure}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failed_sms_send_is_network() {
        let error = report!("HTTP error body").context("Failed to complete SMS 2FA");
        assert!(matches!(classify(error.into(), true, true), Failure::Network));
    }

    #[test]
    fn sms_send_preserves_anisette_failure() {
        let error = report!(Failure::AnisetteUnavailable).context("Failed to complete SMS 2FA");
        assert!(matches!(
            classify(error.into(), true, true),
            Failure::AnisetteUnavailable
        ));
    }

    #[test]
    fn failed_sms_verification_is_two_factor_failure() {
        let error = report!("HTTP error body").context("Failed to verify SMS 2FA");
        assert!(matches!(
            classify(error.into(), true, true),
            Failure::TwoFactorFailed
        ));
    }
}
