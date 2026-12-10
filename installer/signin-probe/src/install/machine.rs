// One job per process. Stdout carries only typed, allowlisted events.
use std::{
    io::{BufRead, Write},
    os::{fd::AsRawFd, unix::fs::PermissionsExt},
    sync::atomic::{AtomicBool, Ordering},
};

use isideload::auth::apple_account::{TwoFactorCallbackParams, TwoFactorCallbackResponse};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::Sha256;
use zeroize::Zeroizing;

use super::*;
use crate::provision::prepare_install;

type JobResult<T> = std::result::Result<T, &'static str>;

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Answer {
    AuthAck,
    InstallAck,
    Start {
        email: Zeroizing<String>,
        password: Zeroizing<String>,
        #[serde(default)]
        stage_pairing: bool,
        target: Option<Target>,
        address: Option<String>,
        #[serde(default)]
        automatic: bool,
        previous_expiry: Option<u64>,
        account_key: Option<String>,
        #[serde(default)]
        reconcile: bool,
    },
    Select {
        index: usize,
    },
    Verify {
        action: String,
        code: Option<Zeroizing<String>>,
        index: Option<usize>,
    },
}

#[derive(Deserialize)]
struct Target {
    device: String,
    scope: String,
}

fn emit(mut event: Value) -> JobResult<()> {
    event["version"] = json!(1);
    let mut stdout = io::stdout().lock();
    writeln!(stdout, "{event}")
        .and_then(|()| stdout.flush())
        .map_err(|_| "disconnected")
}

fn read_answer() -> JobResult<Answer> {
    let mut input = Zeroizing::new(Vec::new());
    let stdin = io::stdin();
    stdin
        .lock()
        .take(16 * 1024)
        .read_until(b'\n', &mut input)
        .map_err(|_| "disconnected")?;
    if input.last() != Some(&b'\n') {
        return Err("disconnected");
    }
    serde_json::from_slice(&input).map_err(|_| "invalid_response")
}

static CANCELLED: AtomicBool = AtomicBool::new(false);

extern "C" fn cancel(_: libc::c_int) {
    CANCELLED.store(true, Ordering::Relaxed);
}

pub(super) async fn wait_for_cancellation() {
    while !CANCELLED.load(Ordering::Relaxed) {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

pub(super) fn check_cancellation() -> JobResult<()> {
    if CANCELLED.load(Ordering::Relaxed) {
        Err("cancelled")
    } else {
        Ok(())
    }
}

fn progress(step: &'static str, percent: u8) -> JobResult<()> {
    check_cancellation()?;
    emit(json!({"type": "progress", "step": step, "percent": percent}))
}

fn choice(event: &'static str, options: Vec<String>) -> JobResult<usize> {
    emit(json!({"type": event, "options": options}))?;
    match read_answer()? {
        Answer::Select { index } if index < options.len() => Ok(index),
        _ => Err("invalid_response"),
    }
}

fn verify(params: TwoFactorCallbackParams) -> JobResult<TwoFactorCallbackResponse> {
    use TwoFactorCallbackResponse::*;
    let numbers: Vec<_> = params
        .numbers
        .iter()
        .map(|number| {
            let suffix = &number.last_two_digits;
            (suffix.len() == 2 && suffix.bytes().all(|b| b.is_ascii_digit())).then_some(suffix)
        })
        .collect();
    emit(json!({
        "type": "need_2fa", "can_submit": !params.unknown, "sms": params.sms,
        "retry": params.last_error.is_some(), "numbers": numbers
    }))?;
    match read_answer()? {
        Answer::Verify {
            action,
            code,
            index,
        } => match action.as_str() {
            "trusted_device" => Ok(SendToDevices),
            "resend" if !params.unknown => Ok(ResendCode),
            "sms" => index
                .and_then(|i| params.numbers.get(i))
                .map(|number| SendSms(number.id))
                .ok_or("invalid_response"),
            "code" if !params.unknown => code
                .filter(|value| value.len() == 6 && value.bytes().all(|b| b.is_ascii_digit()))
                .map(|value| SubmitCode(value.to_string()))
                .ok_or("invalid_response"),
            _ => Err("invalid_response"),
        },
        _ => Err("invalid_response"),
    }
}

fn device_key(udid: &str) -> String {
    let normalized = udid.to_ascii_lowercase().replace('-', "");
    format!(
        "{:x}",
        Sha256::digest(format!("parrot-device/{normalized}"))
    )
}

fn known_udid(directory: &Path, device: &str) -> Option<String> {
    for entry in std::fs::read_dir(directory).ok()?.flatten() {
        let path = entry.path();
        if path.extension().and_then(|ext| ext.to_str()) != Some("mobileprovision") {
            continue;
        }
        let Ok(bytes) = load_profile(&path) else {
            continue;
        };
        let Ok(profile) = ProvisioningProfile::parse(&bytes) else {
            continue;
        };
        if let Some(udid) = profile
            .plist()
            .get("ProvisionedDevices")
            .and_then(plist::Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(plist::Value::as_string)
            .find(|id| crate::provision::valid_udid(id) && device_key(id) == device)
        {
            return Some(udid.to_owned());
        }
    }
    None
}

enum Transport {
    Mux(UsbmuxdProvider),
    Direct(remote::DirectConnection),
}

impl Transport {
    fn provider(&self) -> &dyn IdeviceProvider {
        match self {
            Self::Mux(provider) => provider,
            Self::Direct(connection) => &connection.provider,
        }
    }
}

async fn discover_targets(
    target: Option<&(dyn Fn(&str) -> bool + Sync)>,
    address: Option<&str>,
    known_udid: Option<&str>,
) -> JobResult<Vec<(Phone, Transport)>> {
    let discover = async {
        // An address entered for a new installation is an explicit device choice.
        // Renewal already identifies the phone, so its saved address is a fallback.
        if target.is_none()
            && let Some(address) = address
        {
            let (phone, connection) = remote::discover(address, None).await?;
            return Ok(vec![(phone, Transport::Direct(connection))]);
        }
        let failure = match discover_providers(target).await {
            Ok(phones) => {
                return Ok(phones
                    .into_iter()
                    .map(|(phone, provider)| (phone, Transport::Mux(provider)))
                    .collect());
            }
            Err(Failure::DevicePreflight) => "device_locked",
            Err(_) => "no_device",
        };
        let Some(address) = address else {
            return Err(failure);
        };
        let (phone, connection) = remote::discover(address, known_udid).await?;
        if target.is_some_and(|matches| !matches(&phone.udid)) {
            return Err(failure);
        }
        Ok(vec![(phone, Transport::Direct(connection))])
    };
    tokio::select! {
        biased;
        () = wait_for_cancellation() => Err("cancelled"),
        result = discover => result,
    }
}

fn provisioning_error(error: Failure) -> &'static str {
    match error {
        Failure::CertificateLimit => "certificate_limit",
        Failure::AppIdLimit => "app_id_limit",
        Failure::Unconfirmed => "portal_unconfirmed",
        Failure::Keychain { .. } => "signing_keychain",
        _ => "provisioning_failed",
    }
}

fn disable_core_dumps() -> bool {
    let limit = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // SAFETY: limit is initialized and lives through the call.
    unsafe { libc::setrlimit(libc::RLIMIT_CORE, &limit) == 0 }
}

pub(super) async fn entry() -> ExitCode {
    if !disable_core_dumps() {
        return ExitCode::FAILURE;
    }
    // SAFETY: zero selects this process and its own process group.
    if unsafe { libc::setpgid(0, 0) } != 0 {
        return ExitCode::FAILURE;
    }
    // SAFETY: cancel performs a lock-free atomic store and does not unwind.
    if unsafe { libc::signal(libc::SIGUSR1, cancel as *const () as libc::sighandler_t) }
        == libc::SIG_ERR
    {
        return ExitCode::FAILURE;
    }
    if io::stdin().is_terminal() || io::stdout().is_terminal() {
        return ExitCode::FAILURE;
    }
    // Terminal diagnostics may contain data from Apple or a device. Silence stderr
    // for the entire job, including native libraries and any child processes.
    let Ok(null) = OpenOptions::new().write(true).open("/dev/null") else {
        return ExitCode::FAILURE;
    };
    // SAFETY: both descriptors are valid, and this mode owns process stderr.
    if unsafe { libc::dup2(null.as_raw_fd(), libc::STDERR_FILENO) } < 0 {
        return ExitCode::FAILURE;
    }
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(code) => {
            let _ = emit(json!({"type": "error", "code": code}));
            ExitCode::FAILURE
        }
    }
}

#[derive(Deserialize, Serialize)]
struct PendingInstall {
    device: String,
    bundle: String,
    staging: String,
}

impl PendingInstall {
    fn load(path: &Path) -> JobResult<Option<Self>> {
        let file = match File::open(path) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err("local_storage"),
        };
        let pending: Self =
            serde_json::from_reader(file.take(4096)).map_err(|_| "local_storage")?;
        let valid = pending
            .staging
            .strip_prefix("PublicStaging/Parrot-")
            .is_some_and(|suffix| {
                suffix.len() == 32 && suffix.bytes().all(|b| b.is_ascii_hexdigit())
            });
        if !valid || !pending.bundle.starts_with(BUNDLE_PREFIX) {
            return Err("local_storage");
        }
        Ok(Some(pending))
    }

    fn save(&self, path: &Path) -> JobResult<()> {
        let mut file = tempfile::NamedTempFile::new_in(path.parent().ok_or("local_storage")?)
            .map_err(|_| "local_storage")?;
        serde_json::to_writer(&mut file, self).map_err(|_| "local_storage")?;
        file.as_file().sync_all().map_err(|_| "local_storage")?;
        file.persist_noclobber(path).map_err(|_| "local_storage")?;
        Ok(())
    }

    async fn reconcile(&self, phone: &Phone, provider: &dyn IdeviceProvider) -> JobResult<()> {
        if self.device != device_key(&phone.udid) {
            return Err("reconciliation_required");
        }
        let result = tokio::time::timeout(Duration::from_secs(15), async {
            let mut proxy = InstallationProxyClient::connect(provider).await?;
            lookup(&mut proxy, &self.bundle).await?;
            let mut afc = AfcClient::connect(provider).await?;
            match afc.remove_all(self.staging.clone()).await {
                Ok(()) | Err(IdeviceError::Afc(idevice::afc::errors::AfcError::ObjectNotFound)) => {
                    Ok(())
                }
                Err(error) => Err(error),
            }
        })
        .await;
        match result {
            Ok(Ok(())) => Ok(()),
            _ => Err("reconciliation_required"),
        }
    }
}

fn verified_ipa(input: &Path, directory: &Path) -> JobResult<tempfile::NamedTempFile> {
    ipa::snapshot(input, DEFAULT_SHA256, directory).map_err(|_| "installer_integrity")
}

async fn run() -> JobResult<()> {
    let Answer::Start {
        email,
        password,
        stage_pairing,
        target,
        address,
        automatic,
        previous_expiry,
        account_key,
        reconcile,
    } = read_answer()?
    else {
        return Err("invalid_response");
    };
    if automatic && (target.is_none() || previous_expiry.is_none() || account_key.is_none()) {
        return Err("invalid_response");
    }
    let home = env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .ok_or("local_storage")?;
    let input = env::var_os("PARROT_IPA_PATH")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .ok_or("installer_missing")?;
    if !input.is_file() {
        return Err("installer_missing");
    }
    auth::initialize_tls().map_err(|_| "sign_in_failed")?;
    let (directory, _lock) = private_directory(&home).map_err(|_| "local_storage")?;
    let workspace = tempfile::Builder::new()
        .permissions(std::fs::Permissions::from_mode(0o700))
        .tempdir()
        .map_err(|_| "local_storage")?;
    let input = verified_ipa(&input, workspace.path())?;
    let pending_path = directory.join("pending-install.json");
    let pending = PendingInstall::load(&pending_path)?;
    if pending.is_some() && (automatic || !reconcile) {
        return Err("reconciliation_required");
    }
    let _no_keychain_ui = automatic
        .then(SecKeychain::disable_user_interaction)
        .transpose()
        .map_err(|_| "signing_keychain")?;
    progress("device", 10)?;
    if let (Some(pending), Some(target)) = (&pending, &target) {
        if pending.device != target.device {
            return Err("reconciliation_required");
        }
    }
    let expected = pending
        .as_ref()
        .map(|install| install.device.as_str())
        .or_else(|| target.as_ref().map(|target| target.device.as_str()));
    let matches = |udid: &str| expected.is_some_and(|device| device_key(udid) == device);
    let known = address
        .as_ref()
        .and_then(|_| expected.and_then(|device| known_udid(&directory, device)));
    let mut phones = discover_targets(
        expected.map(|_| &matches as &(dyn Fn(&str) -> bool + Sync)),
        address.as_deref(),
        known.as_deref(),
    )
    .await
    .map_err(|error| {
        if pending.is_some() && matches!(error, "no_device" | "device_locked") {
            "reconciliation_required"
        } else {
            error
        }
    })?;
    let index = if phones.len() == 1 {
        0
    } else {
        choice(
            "need_device_choice",
            phones
                .iter()
                .map(|(phone, _)| format!("iPhone {}", mask(&phone.udid, 4)))
                .collect(),
        )?
    };
    let (phone, initial_transport) = phones.swap_remove(index);
    if let Some(pending) = pending {
        pending
            .reconcile(&phone, initial_transport.provider())
            .await?;
        std::fs::remove_file(&pending_path).map_err(|_| "local_storage")?;
        progress("reconciled", 20)?;
    }
    let udid = &phone.udid;
    let device = device_key(udid);

    progress("sign_in", 25)?;
    if !matches!(read_answer()?, Answer::AuthAck) {
        return Err("invalid_response");
    }
    check_cancellation()?;
    let challenge = AtomicBool::new(false);
    let (mut session, email, signed_in_account) = auth::sign_in_with(email, password, |params| {
        if CANCELLED.load(Ordering::Relaxed) {
            Ok(TwoFactorCallbackResponse::Abort)
        } else if automatic {
            challenge.store(true, Ordering::Relaxed);
            Ok(TwoFactorCallbackResponse::Abort)
        } else {
            verify(params).map_err(io::Error::other)
        }
    })
    .await
    .map_err(|error| {
        if challenge.load(Ordering::Relaxed) {
            "verification_required"
        } else {
            error.category()
        }
    })?;
    if challenge.load(Ordering::Relaxed) {
        return Err("verification_required");
    }

    if account_key
        .as_ref()
        .is_some_and(|expected| expected != &signed_in_account)
    {
        return Err("account_mismatch");
    }
    progress("profile", 45)?;
    let teams = session
        .list_teams()
        .await
        .map_err(|_| "provisioning_failed")?;
    let scope_for = |team_id: &str| format!("{:x}", Sha256::digest(format!("{device}/{team_id}")));
    let eligible: Vec<_> = teams.iter().filter(|team| personal_team(team)).collect();
    let team = if let Some(target) = &target {
        eligible
            .into_iter()
            .find(|team| scope_for(&team.team_id) == target.scope)
            .ok_or("account_mismatch")?
    } else {
        match eligible.as_slice() {
            [] => return Err("no_personal_team"),
            [team] => *team,
            teams => {
                teams[choice(
                    "need_team_choice",
                    teams
                        .iter()
                        .map(|team| format!("Personal Team {}", mask(&team.team_id, 2)))
                        .collect(),
                )?]
            }
        }
    };
    let scope = scope_for(&team.team_id);
    let bundle = format!("{BUNDLE_PREFIX}{}", team.team_id);
    let sensitive = [email.as_str(), udid.as_str(), team.team_id.as_str()];
    let (identity, bytes, expiry) =
        prepare_install(&mut session, team, udid, &directory, &sensitive, false)
            .await
            .map_err(provisioning_error)?;
    let profile = ProvisioningProfile::parse(&bytes).map_err(|_| "provisioning_failed")?;
    let certificate = SecCertificate::from_der(&identity.der).map_err(|_| "signing_keychain")?;
    let fingerprint = format!("{:X}", Sha1::digest(certificate.to_der()));

    let cert = x509_cert::Certificate::from_der(&identity.der).map_err(|_| "signing_failed")?;
    let expires = SystemTime::from(expiry)
        .min(cert.tbs_certificate.validity.not_after.to_system_time())
        .duration_since(SystemTime::UNIX_EPOCH)
        .map_err(|_| "provisioning_failed")?
        .as_secs();
    if previous_expiry.is_some_and(|old| expires <= old) {
        return Err("profile_not_extended");
    }
    progress("sign", 65)?;
    wwdr::ensure_signing_chain(&certificate, &fingerprint).map_err(|_| "signing_failed")?;
    let signed = ipa::sign_snapshot(
        input,
        workspace,
        &ipa::SigningPlan {
            bundle: &bundle,
            team: &team.team_id,
            profile: profile.plist(),
            profile_bytes: &bytes,
            fingerprint: &fingerprint,
            sensitive: &sensitive,
        },
    )
    .map_err(|_| "signing_failed")?;

    progress("device", 65)?;
    let matches = |candidate: &str| same_udid(candidate, udid);
    let (current, transport) = discover_targets(Some(&matches), address.as_deref(), Some(udid))
        .await?
        .pop()
        .ok_or("no_device")?;
    drop(initial_transport);
    progress("install", 80)?;
    if !matches!(read_answer()?, Answer::InstallAck) {
        return Err("invalid_response");
    }
    check_cancellation()?;
    let staging = new_staging_path();
    PendingInstall {
        device: device.clone(),
        bundle: bundle.clone(),
        staging: staging.clone(),
    }
    .save(&pending_path)?;
    install_ipa(
        transport.provider(),
        signed.path(),
        &bundle,
        expiry,
        "",
        &sensitive,
        false,
        Some(staging),
    )
    .await
    .map_err(|_| "install_failed")?;
    let pairing = if !CANCELLED.load(Ordering::Relaxed) && stage_pairing && target.is_none() {
        match &transport {
            Transport::Mux(usb) if current.connection == Connection::Usb => {
                let _ = progress("pair", 95);
                match pairing::paired_usb(usb).await {
                    Ok(usb) if pairing::transfer(&usb, &bundle, false).await.is_ok() => "ready",
                    _ => "failed",
                }
            }
            _ => "usb_required",
        }
    } else {
        "skipped"
    };
    if !CANCELLED.load(Ordering::Relaxed) {
        std::fs::remove_file(&pending_path).map_err(|_| "local_storage")?;
    } else {
        return Err("reconciliation_required");
    }
    emit(
        json!({"type": "done", "expires": expires, "device": device, "scope": scope, "pairing": pairing, "account_key": signed_in_account}),
    )
}

use x509_cert::der::Decode;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn start_frame_selects_address_mode_only_when_provided() {
        let start = |frame| serde_json::from_value::<Answer>(frame).unwrap();
        let mut frame = json!({"type":"start", "email":"fixture", "password":"fixture"});
        assert!(matches!(
            start(frame.clone()),
            Answer::Start { address: None, .. }
        ));
        frame["address"] = json!("phone.example");
        assert!(
            matches!(start(frame), Answer::Start { address: Some(address), .. } if address == "phone.example")
        );
    }

    #[tokio::test]
    async fn address_mode_rejects_invalid_input_before_discovery() {
        assert!(matches!(
            remote::discover("https://phone.example", None).await,
            Err("invalid_address")
        ));
    }

    #[test]
    fn ipa_pin_failure_is_a_local_preflight_error() {
        let workspace = tempfile::tempdir().unwrap();
        let input = workspace.path().join("replacement.ipa");
        std::fs::write(&input, b"synthetic substituted IPA").unwrap();
        assert_eq!(
            verified_ipa(&input, workspace.path()).unwrap_err(),
            "installer_integrity"
        );
    }

    #[test]
    fn cancellation_and_core_limits_in_isolated_process() {
        const CHILD: &str = "PARROT_SYNTHETIC_CORE_TEST";
        if env::var_os(CHILD).is_some() {
            let mut original = libc::rlimit {
                rlim_cur: 0,
                rlim_max: 0,
            };
            // SAFETY: The output pointer is valid.
            assert_eq!(
                unsafe { libc::getrlimit(libc::RLIMIT_CORE, &mut original) },
                0
            );
            assert_ne!(original.rlim_cur, 0);
            assert!(disable_core_dumps());
            // SAFETY: The output pointer is valid.
            assert_eq!(
                unsafe { libc::getrlimit(libc::RLIMIT_CORE, &mut original) },
                0
            );
            assert_eq!((original.rlim_cur, original.rlim_max), (0, 0));
            assert!(check_cancellation().is_ok());
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_time()
                .build()
                .unwrap();
            runtime.block_on(async {
                assert!(
                    tokio::time::timeout(Duration::from_millis(5), wait_for_cancellation())
                        .await
                        .is_err()
                );
                cancel(libc::SIGUSR1);
                assert!(
                    tokio::time::timeout(Duration::from_secs(1), wait_for_cancellation())
                        .await
                        .is_ok()
                );
            });
            assert_eq!(check_cancellation(), Err("cancelled"));
            return;
        }
        let status = std::process::Command::new("/bin/sh")
            .args(["-c", "ulimit -c 1024 && exec \"$@\""])
            .arg("parrot-fixture")
            .arg(env::current_exe().unwrap())
            .args([
                "--exact",
                "install::machine::tests::cancellation_and_core_limits_in_isolated_process",
            ])
            .env(CHILD, "synthetic")
            .status()
            .unwrap();
        assert!(status.success());
    }

    #[test]
    fn unresolved_install_is_persisted_and_cannot_be_overwritten() {
        let workspace = tempfile::tempdir().unwrap();
        let path = workspace.path().join("pending-install.json");
        assert!(PendingInstall::load(&path).unwrap().is_none());
        let pending = PendingInstall {
            device: device_key("fixture"),
            bundle: format!("{BUNDLE_PREFIX}FIXTURE"),
            staging: new_staging_path(),
        };
        pending.save(&path).unwrap();
        assert_eq!(pending.save(&path), Err("local_storage"));
        let stored = PendingInstall::load(&path).unwrap().unwrap();
        assert_eq!(stored.device, pending.device);
        assert_eq!(stored.bundle, pending.bundle);
        assert_eq!(stored.staging, pending.staging);
    }

    #[test]
    fn installation_acknowledgements_are_distinct() {
        let auth = serde_json::from_str::<Answer>(r#"{"type":"auth_ack"}"#).unwrap();
        let install = serde_json::from_str::<Answer>(r#"{"type":"install_ack"}"#).unwrap();
        assert!(matches!(auth, Answer::AuthAck));
        assert!(matches!(install, Answer::InstallAck));
    }
}
