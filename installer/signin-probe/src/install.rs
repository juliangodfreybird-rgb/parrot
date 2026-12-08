mod ipa;
mod machine;
mod pairing;
mod remote;
mod wwdr;

use std::{
    env,
    fs::{File, OpenOptions},
    io::{self, IsTerminal, Read},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    process::ExitCode,
    time::{Duration, SystemTime},
};

use apple_codesign_quick::ProvisioningProfile;
use idevice::{
    IdeviceError, IdeviceService,
    afc::{AfcClient, opcode::AfcFopenMode},
    installation_proxy::{InstallationProxyClient, InstallationProxyError},
    provider::{IdeviceProvider, UsbmuxdProvider},
    usbmuxd::{Connection, UsbmuxdAddr},
};
use isideload::dev::{certificates::CertificatesApi, teams::TeamsApi};
use plist::{Dictionary, Value};
use security_framework::{certificate::SecCertificate, os::macos::keychain::SecKeychain};
use sha1::{Digest, Sha1};

use crate::{
    auth,
    provision::{
        BUNDLE_PREFIX, Failure, NOT_FOUND, Phone, certificate_public_key, consent, discover_phones,
        installer_label, mask, matching_certificate, personal_team, preferred_devices,
        private_directory, profile_path, same_udid, select, tagged_public_keys, verify_identity,
        verify_profile,
    },
};

const DEFAULT_SHA256: &str = "fd453d783086a0bc7d9fb5fb4cece9ccc1beef6427b77f95aab9dd52a69b5cde";
type Result<T> = std::result::Result<T, String>;

fn diagnostic(message: &str, sensitive: &[&str]) -> String {
    message
        .lines()
        .take(12)
        .map(|line| {
            line.split_whitespace()
                .map(|word| auth::safe_apple_message(word, sensitive).to_string())
                .collect::<Vec<_>>()
                .join(" ")
                .chars()
                .take(300)
                .collect::<String>()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn install_error(error: IdeviceError, sensitive: &[&str]) -> String {
    let message = error.to_string();
    let normalized = message.to_ascii_lowercase();
    if matches!(error, IdeviceError::DeviceLocked)
        || normalized.contains("device is locked")
        || normalized.contains("devicelocked")
        || normalized.contains("passwordprotected")
    {
        "device_locked — Unlock your iPhone and keep it unlocked during installation.".into()
    } else if matches!(error, IdeviceError::DeviceNotFound) {
        Failure::NoDevice.message().into_owned()
    } else {
        format!("install_failed — {}", diagnostic(&message, sensitive))
    }
}

fn already_installed(error: &IdeviceError) -> bool {
    if let IdeviceError::InstallationProxy(InstallationProxyError::OperationFailed(message)) = error
    {
        let message = message.to_ascii_lowercase();
        return message.contains("already installed") || message.contains("alreadyinstalled");
    }
    false
}

fn usb_address() -> UsbmuxdAddr {
    UsbmuxdAddr::UnixSocket(UsbmuxdAddr::SOCKET_FILE.into())
}

async fn provider_for(phone: &Phone) -> Result<UsbmuxdProvider> {
    let no_device = || Failure::NoDevice.message().into_owned();
    let address = usb_address();
    let mut mux = address.connect(1).await.map_err(|_| no_device())?;
    let devices = mux.get_devices().await.map_err(|_| no_device())?;
    let device = preferred_devices(devices)
        .into_iter()
        .find(|d| d.connection_type == phone.connection && same_udid(&d.udid, &phone.udid))
        .ok_or_else(no_device)?;
    Ok(device.to_provider(address, installer_label(&device.connection_type)))
}

async fn lookup(
    proxy: &mut InstallationProxyClient,
    bundle: &str,
) -> std::result::Result<Option<Value>, IdeviceError> {
    let mut apps = proxy
        .get_apps(Some("User"), Some(vec![bundle.to_owned()]))
        .await?;
    Ok(apps.remove(bundle))
}

async fn upload(afc: &mut AfcClient, local: &Path, remote: &str, sensitive: &[&str]) -> Result<()> {
    let io_failure = |_| "install_failed — Could not read the staged IPA.".to_owned();
    let mut local = File::open(local).map_err(io_failure)?;
    let total = local.metadata().map_err(io_failure)?.len().max(1);
    let map = |error| install_error(error, sensitive);
    let mut file = afc.open(remote, AfcFopenMode::WrOnly).await.map_err(map)?;
    let mut buffer = vec![0; 1024 * 1024];
    let mut uploaded = 0;
    let mut previous = 0;
    let result = async {
        loop {
            let count = local.read(&mut buffer).map_err(io_failure)?;
            if count == 0 {
                break;
            }
            machine::check_cancellation().map_err(str::to_owned)?;
            file.write_entire(&buffer[..count]).await.map_err(map)?;
            uploaded += count as u64;
            let percent = uploaded * 70 / total;
            if percent != previous {
                eprintln!("Installing Parrot… {percent}%");
                previous = percent;
            }
        }
        Ok(())
    }
    .await;
    let closed = file.close().await.map_err(map);
    result.and(closed)
}

fn new_staging_path() -> String {
    format!("PublicStaging/Parrot-{:032x}", rand::random::<u128>())
}

async fn install_ipa(
    provider: &dyn IdeviceProvider,
    file: &Path,
    bundle: &str,
    expiry: plist::Date,
    masked_bundle: &str,
    sensitive: &[&str],
    interactive: bool,
    staging: Option<String>,
) -> Result<String> {
    let map = |error| install_error(error, sensitive);
    let timeout = || "install_failed — iPhone request timed out.".to_owned();
    let upgrade = tokio::time::timeout(Duration::from_secs(15), async {
        let mut proxy = InstallationProxyClient::connect(provider).await?;
        lookup(&mut proxy, bundle).await.map(|info| info.is_some())
    })
    .await
    .map_err(|_| timeout())?
    .map_err(map)?;
    if interactive {
        let operation = if upgrade {
            "Upgrade Parrot in place. The existing pairing import is preserved by the upgrade."
        } else {
            "Install a NEW app called Parrot next to any existing iloader copy. The installer will offer to transfer a pairing file for the new copy."
        };
        consent(&format!(
        "Bundle ID {masked_bundle}\n{operation}\nFree Apple accounts can have up to 3 sideloaded apps on the iPhone."
    ))
    .map_err(|error| error.message().into_owned())?;
    }
    check_expiry(expiry)?;

    let mut afc = tokio::time::timeout(Duration::from_secs(15), AfcClient::connect(provider))
        .await
        .map_err(|_| timeout())?
        .map_err(map)?;
    let staging = staging.unwrap_or_else(new_staging_path);
    tokio::time::timeout(Duration::from_secs(15), afc.mk_dir(staging.as_str()))
        .await
        .map_err(|_| timeout())?
        .map_err(map)?;
    let remote = format!("{staging}/Parrot.ipa");
    eprintln!("Installing Parrot… 0%");
    let mut timed_out = false;
    let result = async {
        tokio::select! {
            result = tokio::time::timeout(Duration::from_secs(90), upload(&mut afc, file, &remote, sensitive)) => {
                result.map_err(|_| timeout())??;
            }
            () = machine::wait_for_cancellation(), if !interactive => return Err("cancelled".into()),
        }
        machine::check_cancellation().map_err(str::to_owned)?;
        check_expiry(expiry)?;
        let progress = |(percent, ()): (u64, ())| async move {
            eprintln!("Installing Parrot… {}%", 70 + percent.min(100) * 30 / 100);
        };
        let options = Value::Dictionary(Dictionary::from_iter([
            ("CFBundleIdentifier", Value::String(bundle.into())),
        ]));
        let operation = async {
            let mut proxy = InstallationProxyClient::connect(provider).await?;
            if !upgrade {
                match proxy
                    .install_with_callback(remote.as_str(), Some(options.clone()), progress, ())
                    .await
                {
                    Err(error) if already_installed(&error) => {
                        // Reconnect after the failed command and confirm the exact bundle ID.
                        proxy = InstallationProxyClient::connect(provider).await?;
                        if lookup(&mut proxy, bundle).await?.is_none() {
                            return Err(error);
                        }
                        proxy = InstallationProxyClient::connect(provider).await?;
                    }
                    result => return result,
                }
            }
            proxy
                .upgrade_with_callback(remote.as_str(), Some(options), progress, ())
                .await
        };
        let response = tokio::select! {
            result = tokio::time::timeout(Duration::from_secs(300), operation) => result.ok(),
            () = machine::wait_for_cancellation(), if !interactive => None,
        };
        match response {
            Some(Ok(())) => {}
            Some(Err(error)) => {
                timed_out = !interactive;
                return Err(map(error));
            }
            None => {
                timed_out = true;
                return Err("install_failed — The iPhone may still be installing. Check the iPhone before retrying.".into());
            }
        };
        let installed = tokio::time::timeout(Duration::from_secs(15), async {
            let mut verification = InstallationProxyClient::connect(provider).await?;
            lookup(&mut verification, bundle).await
        })
        .await
        .map_err(|_| timeout())?
        .map_err(map)?;
        let info = installed
            .as_ref()
            .and_then(Value::as_dictionary)
            .ok_or("install_failed — Installation Proxy did not return the installed bundle.")?;
        let version = ["CFBundleShortVersionString", "CFBundleVersion"]
            .iter()
            .find_map(|key| {
                info.get(*key)
                    .and_then(Value::as_string)
                    .filter(|s| !s.is_empty())
            })
            .ok_or("install_failed — The installed app has no version in Installation Proxy.")?;
        eprintln!("Installing Parrot… 100%");
        Ok(diagnostic(version, sensitive))
    }
    .await;
    if !timed_out
        && !matches!(
            tokio::time::timeout(Duration::from_secs(10), afc.remove_all(staging)).await,
            Ok(Ok(()))
        )
    {
        eprintln!("The iPhone did not confirm removal of the temporary AFC staging directory.");
    }
    result
}

fn check_expiry(expiry: plist::Date) -> Result<()> {
    if SystemTime::from(expiry) <= SystemTime::now() {
        return Err("profile_mismatch — The saved profile has expired. Run step 2 (parrot-provision-probe) again.".into());
    }
    Ok(())
}

fn load_profile(path: &Path) -> Result<Vec<u8>> {
    let mismatch = |_| {
        "profile_mismatch — Could not read the saved profile. Run step 2 (parrot-provision-probe) again.".to_owned()
    };
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW_ANY | libc::O_NONBLOCK)
        .open(path)
        .map_err(mismatch)?;
    let metadata = file.metadata().map_err(mismatch)?;
    // SAFETY: geteuid has no arguments or preconditions.
    if !metadata.is_file()
        || metadata.uid() != unsafe { libc::geteuid() }
        || metadata.mode() & 0o777 != 0o600
        || metadata.len() > 1024 * 1024
    {
        return Err("profile_mismatch — The saved profile must be a private step 2 file.".into());
    }
    let mut bytes = Vec::new();
    file.take(1024 * 1024 + 1)
        .read_to_end(&mut bytes)
        .map_err(mismatch)?;
    if bytes.len() > 1024 * 1024 {
        return Err("profile_mismatch — The saved profile exceeds 1 MiB.".into());
    }
    Ok(bytes)
}

fn arguments(home: &Path) -> Result<(PathBuf, String, bool)> {
    let mut input = None;
    let mut hash = None;
    let mut dry_run = false;
    let mut args = env::args_os().skip(1);
    let usage = "Usage: parrot-install-probe [--ipa PATH] [--sha256 SHA256] [--dry-run] | --stage-pairing-only";
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--ipa") if input.is_none() => {
                input = Some(PathBuf::from(args.next().ok_or(usage)?))
            }
            Some("--sha256") if hash.is_none() => {
                let value = args
                    .next()
                    .and_then(|s| s.into_string().ok())
                    .ok_or(usage)?;
                if value.len() != 64 || !value.bytes().all(|b| b.is_ascii_hexdigit()) {
                    return Err(usage.into());
                }
                hash = Some(value.to_ascii_lowercase());
            }
            Some("--dry-run") if !dry_run => dry_run = true,
            _ => return Err(usage.into()),
        }
    }
    Ok((
        input.unwrap_or_else(|| home.join("Downloads/Parrot-test-tools/Parrot-iPhone.ipa")),
        hash.unwrap_or_else(|| DEFAULT_SHA256.to_owned()),
        dry_run,
    ))
}

pub async fn entry() -> ExitCode {
    if env::args_os().skip(1).eq(["--json"]) {
        return machine::entry().await;
    }
    std::panic::set_hook(Box::new(|_| {
        eprintln!("other — The install probe could not complete.")
    }));
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            if !error.is_empty() {
                eprintln!("{error}");
            }
            ExitCode::FAILURE
        }
    }
}

async fn run() -> Result<()> {
    let report = |failure: Failure| failure.message().into_owned();
    let home = env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or_else(|| report(Failure::LocalStorage))?;
    let stage_only = env::args_os().skip(1).eq(["--stage-pairing-only"]);
    let install_args = if stage_only {
        None
    } else {
        Some(arguments(&home)?)
    };
    if !io::stdin().is_terminal() || !io::stderr().is_terminal() {
        return Err("terminal_required — Run the install probe in an interactive Terminal.".into());
    }
    auth::initialize_tls().map_err(|error| error.to_string())?;
    let Some((input, hash, dry_run)) = install_args else {
        let (_directory, _lock) = private_directory(&home).map_err(report)?;
        return pairing::standalone().await;
    };
    let phones = discover_phones(false).await.map_err(|error| {
        if error == Failure::DevicePreflight {
            "device_locked — Unlock your iPhone and trust this Mac, then retry.".into()
        } else {
            report(error)
        }
    })?;
    let index = if phones.len() == 1 {
        0
    } else {
        for (index, phone) in phones.iter().enumerate() {
            eprintln!("{}. iPhone {}", index + 1, mask(&phone.udid, 4));
        }
        select(phones.len()).map_err(report)?
    };
    let udid = &phones[index].udid;
    eprintln!("iPhone {}", mask(udid, 4));
    let (directory, _lock) = private_directory(&home).map_err(report)?;
    let (mut session, email) = auth::sign_in().await.map_err(|error| {
        error.print(false);
        String::new()
    })?;
    let teams = session
        .list_teams()
        .await
        .map_err(|_| report(Failure::Portal))?;
    let eligible: Vec<_> = teams.iter().filter(|team| personal_team(team)).collect();
    let team = match eligible.as_slice() {
        [] => return Err(report(Failure::NoPersonalTeam)),
        [team] => *team,
        teams => {
            for (index, team) in teams.iter().enumerate() {
                eprintln!("{}. Personal Team {}", index + 1, mask(&team.team_id, 2));
            }
            teams[select(teams.len()).map_err(report)?]
        }
    };
    let bundle = format!("{BUNDLE_PREFIX}{}", team.team_id);
    let masked_bundle = format!("{BUNDLE_PREFIX}{}", mask(&team.team_id, 2));
    let normalized_udid = udid.replace('-', "");
    let mut sensitive: Vec<&str> = vec![&email, udid, &normalized_udid];
    sensitive.extend(teams.iter().map(|team| team.team_id.as_str()));

    let keychain = SecKeychain::default()
        .map_err(|error| report(Failure::keychain("open_default_keychain", error.code())))?;
    let keys = tagged_public_keys(&keychain, &team.team_id).map_err(report)?;
    let missing = || {
        "signing_failed — No current step 2 signing identity matches the saved profile. Run step 2 (parrot-provision-probe).".to_owned()
    };
    if keys.is_empty() {
        return Err(missing());
    }
    let bytes = load_profile(&profile_path(&directory, &team.team_id, udid))?;
    let mismatch = || {
        "profile_mismatch — The saved profile must match the Personal Team, bundle ID, iPhone and active certificate. Run step 2 (parrot-provision-probe) again.".to_owned()
    };
    let profile = ProvisioningProfile::parse(&bytes).map_err(|_| mismatch())?;
    if let Some(prefixes) = profile
        .plist()
        .get("ApplicationIdentifierPrefix")
        .and_then(Value::as_array)
    {
        sensitive.extend(prefixes.iter().filter_map(Value::as_string));
    }
    let profile_certs = profile
        .plist()
        .get("DeveloperCertificates")
        .and_then(Value::as_array)
        .ok_or_else(mismatch)?;
    let certificates = session
        .list_ios_certs(team)
        .await
        .map_err(|_| report(Failure::Portal))?;
    // Match the portal record, local tagged key and saved profile to the same certificate.
    let now = SystemTime::now();
    let active: Vec<_> = certificates
        .iter()
        .filter_map(|entry| matching_certificate(std::slice::from_ref(entry), &keys, now))
        .collect();
    if active.is_empty() {
        return Err(missing());
    }
    let (der, cert) = active
        .iter()
        .find_map(|(entry, cert)| {
            let der: &[u8] = entry.cert_content.as_ref()?.as_ref();
            profile_certs
                .iter()
                .any(|value| value.as_data() == Some(der))
                .then_some((der, cert))
        })
        .ok_or_else(mismatch)?;
    let expiry = verify_profile(profile.plist(), &team.team_id, &bundle, udid, der, now)
        .map_err(|_| mismatch())?;
    let certificate = SecCertificate::from_der(der).map_err(|_| missing())?;
    verify_identity(
        &keychain,
        &certificate,
        certificate_public_key(cert).ok_or_else(missing)?,
    )
    .map_err(|error| match error {
        Failure::Keychain {
            status: NOT_FOUND, ..
        } => missing(),
        _ => format!("signing_failed — {}", report(error)),
    })?;
    let fingerprint = format!("{:X}", Sha1::digest(certificate.to_der()));

    wwdr::ensure_signing_chain(&certificate, &fingerprint)?;
    let signed = ipa::sign(
        &input,
        &hash,
        &ipa::SigningPlan {
            bundle: &bundle,
            team: &team.team_id,
            profile: profile.plist(),
            profile_bytes: &bytes,
            fingerprint: &fingerprint,
            sensitive: &sensitive,
        },
    )?;
    if dry_run {
        println!(
            "Signed and verified {masked_bundle}. Profile expiry {}.",
            expiry.to_xml_format()
        );
        return Ok(());
    }
    let provider = provider_for(&phones[index]).await?;
    let version = install_ipa(
        &provider,
        signed.path(),
        &bundle,
        expiry,
        &masked_bundle,
        &sensitive,
        true,
        None,
    )
    .await?;
    println!(
        "Installed {masked_bundle}\nVersion {version}\nProfile expiry {}",
        expiry.to_xml_format()
    );
    if phones[index].connection != Connection::Usb {
        eprintln!("Connect by USB to transfer a pairing file with --stage-pairing-only.");
    } else if let Err(error) = pairing::after_install(&provider, &bundle).await {
        eprintln!("Installed. Pairing handoff did not finish. {error}");
        eprintln!(
            "To retry the USB handoff, run ./installer/build/parrot-install-probe --stage-pairing-only."
        );
    }
    println!(
        "Open Parrot on your iPhone. If iOS says Untrusted Developer: Settings → General → VPN & Device Management → trust your Apple ID."
    );
    println!("Free-account apps also require Developer Mode.");
    Ok(())
}
