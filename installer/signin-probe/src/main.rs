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
    AppleRefusedRequest,
    TwoFactorFailed,
    AccountAgreementNeeded,
    Network,
    Other,
}

impl Failure {
    fn label_and_hint(self) -> (&'static str, &'static str) {
        match self {
            Self::AnisetteUnavailable => (
                "anisette_unavailable",
                "Rebuild the probe and its sibling helper together in a trusted, non-shared directory.",
            ),
            Self::AppleRejectedCredentials => (
                "apple_rejected_credentials",
                "Check your Apple ID and password.",
            ),
            Self::AppleRefusedRequest => (
                "apple_refused_request",
                "Apple refused this Mac's sign-in request. Try again later; if it keeps happening, use iloader.",
            ),
            Self::TwoFactorFailed => (
                "two_factor_failed",
                "Check your verification code or try another trusted method.",
            ),
            Self::AccountAgreementNeeded => (
                "account_agreement_needed",
                "Review pending agreements in your Apple Developer account.",
            ),
            Self::Network => (
                "network",
                "Check your connection and try again when Apple’s services are reachable.",
            ),
            Self::Other => (
                "other",
                "The probe could not complete. Check your terminal and Apple account status.",
            ),
        }
    }
}

impl std::fmt::Display for Failure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let (label, hint) = self.label_and_hint();
        write!(formatter, "{label} — {hint}")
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

fn classify(report: &Report, during_login: bool, challenged: bool) -> Failure {
    let mut two_factor = challenged;
    let mut grandslam_response = false;
    for cause in report.iter_reports() {
        if let Some(context) = cause.downcast_current_context::<&'static str>() {
            two_factor |= context.contains("2FA");
            grandslam_response |= *context == "Received error response from grandslam";
        }
        if let Some(failure) = cause.downcast_current_context::<Failure>() {
            return *failure;
        }
        if let Some(error) = cause.downcast_current_context::<SideloadError>() {
            if during_login && matches!(error, SideloadError::AuthWithMessage(-20970, _)) {
                return Failure::AppleRejectedCredentials;
            }
            let message = match error {
                SideloadError::AuthWithMessage(_, message)
                | SideloadError::DeveloperError(_, message) => {
                    Zeroizing::new(message.to_ascii_lowercase())
                }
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
            if during_login
                && grandslam_response
                && matches!(
                    error.status().map(|status| status.as_u16()),
                    Some(403 | 503)
                )
                && error.url().and_then(|url| url.host_str()) == Some("gsa.apple.com")
            {
                return Failure::AppleRefusedRequest;
            }
            if error.is_connect() || error.is_timeout() {
                return Failure::Network;
            }
        }
    }
    if during_login && two_factor {
        Failure::TwoFactorFailed
    } else {
        Failure::Other
    }
}

struct ProbeError {
    failure: Failure,
    apple: Option<(i64, Zeroizing<String>)>,
}

impl From<Failure> for ProbeError {
    fn from(failure: Failure) -> Self {
        Self {
            failure,
            apple: None,
        }
    }
}

impl ProbeError {
    fn from_report(report: Report, during_login: bool, challenged: bool, secrets: &[&str]) -> Self {
        let failure = classify(&report, during_login, challenged);
        let apple = report.iter_reports().find_map(|cause| {
            let SideloadError::AuthWithMessage(code, message) =
                cause.downcast_current_context::<SideloadError>()?
            else {
                return None;
            };
            Some((*code, safe_apple_message(message, secrets)))
        });
        Self { failure, apple }
    }
}

fn safe_apple_message(message: &str, secrets: &[&str]) -> Zeroizing<String> {
    let cleaned = Zeroizing::new(
        message
            .chars()
            .filter(|character| !character.is_control())
            .collect::<String>(),
    );
    let lower = Zeroizing::new(cleaned.to_lowercase());
    if [message, cleaned.as_str()]
        .iter()
        .any(|text| text.contains('@'))
        || secrets.iter().any(|secret| {
            !secret.is_empty()
                && (message.contains(secret)
                    || lower.contains(Zeroizing::new(secret.to_lowercase()).as_str()))
        })
    {
        return Zeroizing::new("[redacted]".into());
    }

    // Verification codes and opaque tokens can appear in server-supplied text.
    let mut safe = Zeroizing::new(String::new());
    for word in cleaned.split_whitespace() {
        if !safe.is_empty() {
            safe.push(' ');
        }
        let code_like = word
            .split(|c: char| !c.is_ascii_digit())
            .any(|digits| digits.len() >= 6);
        let token_like = word.len() >= 16
            && word
                .chars()
                .any(|c| c.is_ascii_digit() || matches!(c, '/' | '=' | '+' | '_' | '-'))
            || word.len() >= 24;
        safe.push_str(if code_like || token_like {
            "[redacted]"
        } else {
            word
        });
    }
    safe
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

async fn run() -> Result<(), ProbeError> {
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
        return Err(Failure::Other.into());
    }

    let password =
        Zeroizing::new(rpassword::prompt_password("Password: ").map_err(|_| Failure::Other)?);
    if password.is_empty() {
        return Err(Failure::Other.into());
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
    let mut account = login.map_err(|error| {
        ProbeError::from_report(
            error,
            true,
            challenged.load(Ordering::Relaxed),
            &[address, &password],
        )
    })?;
    drop(password);
    let redaction_email = Zeroizing::new(address.to_ascii_lowercase());
    drop(email);
    let mut session = DeveloperSession::from_account(&mut account)
        .await
        .map_err(|error| ProbeError::from_report(error, false, false, &[&redaction_email]))?;
    let teams = session
        .list_teams()
        .await
        .map_err(|error| ProbeError::from_report(error, false, false, &[&redaction_email]))?;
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
    stdout.flush().map_err(|_| Failure::Other)?;
    Ok(())
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    // Keep dependency panic messages out of diagnostics, even with RUST_BACKTRACE set.
    std::panic::set_hook(Box::new(|_| eprintln!("{}", Failure::Other)));
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(ProbeError { failure, apple }) => {
            eprintln!("{failure}");
            if let Some((code, message)) = apple {
                let (label, _) = failure.label_and_hint();
                eprintln!("{label} (Apple {code}: {})", message.as_str());
            }
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn apple_rejection_with_message() {
        let message = "Your account information was entered incorrectly.";
        let error = report!(SideloadError::AuthWithMessage(-20970, message.into()));
        let diagnostic = ProbeError::from_report(error.into(), true, false, &[]);
        assert!(matches!(
            diagnostic.failure,
            Failure::AppleRejectedCredentials
        ));
        let (code, text) = diagnostic.apple.unwrap();
        assert_eq!(code, -20970);
        assert_eq!(text.as_str(), message);
    }

    #[test]
    fn grandslam_http_refusal_is_specific_to_apple_login() {
        use reqwest::ResponseBuilderExt;

        for (status, host, during_login, refused) in [
            (503_u16, "gsa.apple.com", true, true),
            (403, "gsa.apple.com", true, true),
            (503, "example.invalid", true, false),
            (503, "gsa.apple.com", false, false),
            (429, "gsa.apple.com", true, false),
        ] {
            let response = http::Response::builder()
                .status(status)
                .url(
                    format!("https://{host}/grandslam/GsService2")
                        .parse()
                        .unwrap(),
                )
                .body("")
                .unwrap();
            let error = reqwest::Response::from(response)
                .error_for_status()
                .unwrap_err();
            let report = report!(error).context("Received error response from grandslam");
            let failure = classify(&report.into(), during_login, false);
            assert!(matches!(failure, Failure::AppleRefusedRequest) == refused);
            assert!(!matches!(failure, Failure::Network));
        }
    }

    #[test]
    fn apple_message_redacts_secrets_and_controls() {
        assert_eq!(
            safe_apple_message("Invalid password hunter2", &["hunter2"]).as_str(),
            "[redacted]",
        );
        assert_eq!(
            safe_apple_message("Contact person@example.invalid", &[]).as_str(),
            "[redacted]",
        );
        assert_eq!(
            safe_apple_message("Code 123456 or token YWJjZGVmZ2hpamtsbW5vcA==.\u{1b}", &[])
                .as_str(),
            "Code [redacted] or token [redacted]",
        );
    }

    #[test]
    fn failed_sms_send_without_transport_error_is_two_factor_failure() {
        let error = report!("HTTP error body").context("Failed to complete SMS 2FA");
        assert!(matches!(
            classify(&error.into(), true, true),
            Failure::TwoFactorFailed
        ));
    }

    #[test]
    fn sms_send_preserves_anisette_failure() {
        let error = report!(Failure::AnisetteUnavailable).context("Failed to complete SMS 2FA");
        assert!(matches!(
            classify(&error.into(), true, true),
            Failure::AnisetteUnavailable
        ));
    }

    #[test]
    fn failed_sms_verification_is_two_factor_failure() {
        let error = report!("HTTP error body").context("Failed to verify SMS 2FA");
        assert!(matches!(
            classify(&error.into(), true, true),
            Failure::TwoFactorFailed
        ));
    }
}
