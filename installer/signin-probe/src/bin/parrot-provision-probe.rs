#[path = "../auth.rs"]
mod auth;

use std::{
    env,
    fs::{self, DirBuilder, File, OpenOptions},
    io::{self, IsTerminal, Write},
    os::{
        fd::AsRawFd,
        unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
    },
    path::{Path, PathBuf},
    process::ExitCode,
    time::{Duration, SystemTime},
};

use apple_codesign_quick::ProvisioningProfile;
use core_foundation::{base::TCFType, data::CFData, dictionary::CFDictionary, string::CFString};
use idevice::{
    IdeviceService,
    installation_proxy::InstallationProxyClient,
    lockdown::LockdownClient,
    provider::IdeviceProvider,
    usbmuxd::{Connection, UsbmuxdAddr},
};
use isideload::{
    SideloadError,
    dev::{
        app_ids::{AppId, AppIdsApi},
        certificates::{CertificatesApi, DevelopmentCertificate},
        developer_session::DeveloperSession,
        devices::DevicesApi,
        teams::{DeveloperTeam, TeamsApi},
    },
};
use plist::{Dictionary, Value};
use rcgen::{CertificateParams, DnType, PKCS_RSA_SHA256, PublicKeyData, SigningKey};
use rootcause::prelude::*;
use rsa::{RsaPrivateKey, pkcs1::EncodeRsaPrivateKey};
use security_framework::{
    certificate::SecCertificate,
    item::{
        AddRef, ItemAddOptions, ItemAddValue, ItemClass, ItemSearchOptions, KeyClass, Location,
        Reference, SearchResult,
    },
    key::{Algorithm, SecKey},
    os::macos::keychain::SecKeychain,
};
use security_framework_sys::{
    item::{kSecAttrKeyClass, kSecAttrKeyClassPrivate, kSecAttrKeyType, kSecAttrKeyTypeRSA},
    key::SecKeyCreateWithData,
};
use sha2::{Digest, Sha256};
use x509_cert::{Certificate, der::Decode};

const BUNDLE_PREFIX: &str = "app.parrot.ParrotPhone.";
const NOT_FOUND: i32 = -25300;
const DUPLICATE_ITEM: i32 = -25299;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Failure {
    NoDevice,
    DevicePreflight,
    NoPersonalTeam,
    CertificateLimit,
    AppIdLimit,
    DeviceLimit,
    Keychain,
    Profile,
    LocalStorage,
    Busy,
    Terminal,
    Cancelled,
    Portal,
    Unconfirmed,
}

impl Failure {
    fn message(self) -> &'static str {
        match self {
            Self::NoDevice => "no_device — Connect your iPhone by USB and unlock it.",
            Self::DevicePreflight => {
                "device_preflight — Unlock your iPhone and trust this Mac, then retry."
            }
            Self::NoPersonalTeam => {
                "no_personal_team — Apple returned no active team identified as a Personal Team."
            }
            Self::CertificateLimit => {
                "certificate_limit — Apple has reached the team's development certificate limit."
            }
            Self::AppIdLimit => {
                "app_id_limit — This Personal Team has reached its 10 App IDs per week. Wait for an existing App ID to expire."
            }
            Self::DeviceLimit => {
                "device_limit — Apple has reached this Personal Team's iOS device registration limit. Wait for a registration to expire."
            }
            Self::Keychain => {
                "keychain_error — Unlock your login Keychain and allow Parrot to use its signing key, then retry."
            }
            Self::Profile => {
                "invalid_profile — Apple did not return a current development profile for this team, iPhone, bundle ID and certificate."
            }
            Self::LocalStorage => {
                "local_storage — Check ownership and permissions of the Parrot installer folder in Application Support."
            }
            Self::Busy => "busy — Another Parrot provisioning probe is running on this Mac.",
            Self::Terminal => {
                "terminal_required — Run the provisioning probe in an interactive Terminal."
            }
            Self::Cancelled => "cancelled — Provisioning stopped at your confirmation prompt.",
            Self::Portal => {
                "portal_error — Apple rejected the request or could not be reached. Check your connection and developer account status."
            }
            Self::Unconfirmed => {
                "portal_change_unconfirmed — Apple did not confirm the requested change. Wait for its records to update before running again. The next run checks existing records first."
            }
        }
    }
}

fn prompt(message: &str) -> Result<String, Failure> {
    eprint!("{message}");
    io::stderr().flush().map_err(|_| Failure::Terminal)?;
    let mut answer = String::new();
    io::stdin()
        .read_line(&mut answer)
        .map_err(|_| Failure::Terminal)?;
    Ok(answer.trim_end_matches(['\r', '\n']).to_owned())
}

fn consent(action: &str) -> Result<(), Failure> {
    eprintln!("{action}");
    if prompt("Type yes to proceed [default no]: ")? == "yes" {
        Ok(())
    } else {
        Err(Failure::Cancelled)
    }
}

fn select(count: usize) -> Result<usize, Failure> {
    prompt("Enter a number or press Return to cancel: ")?
        .parse::<usize>()
        .ok()
        .filter(|n| (1..=count).contains(n))
        .map(|n| n - 1)
        .ok_or(Failure::Cancelled)
}

fn mask(id: &str, edge: usize) -> String {
    if id.len() <= edge * 2 || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
        return "…".into();
    }
    format!("{}…{}", &id[..edge], &id[id.len() - edge..])
}

fn same_udid(a: &str, b: &str) -> bool {
    a.bytes()
        .filter(|&b| b != b'-')
        .map(|b| b.to_ascii_lowercase())
        .eq(b
            .bytes()
            .filter(|&b| b != b'-')
            .map(|b| b.to_ascii_lowercase()))
}

struct Phone {
    udid: String,
    installed_bundles: Vec<String>,
}

async fn discover_phones() -> Result<Vec<Phone>, Failure> {
    let address = UsbmuxdAddr::UnixSocket(UsbmuxdAddr::SOCKET_FILE.into());
    let mut mux = address.connect(1).await.map_err(|_| Failure::NoDevice)?;
    let devices = mux.get_devices().await.map_err(|_| Failure::NoDevice)?;
    let mut phones = Vec::new();
    let mut preflight_failed = false;
    for device in devices
        .into_iter()
        .filter(|d| d.connection_type == Connection::Usb)
    {
        let provider = device.to_provider(address.clone(), "Parrot Installer");
        let result = tokio::time::timeout(Duration::from_secs(10), async {
            let mut lockdown = LockdownClient::connect(&provider).await?;
            let product = lockdown.get_value(Some("ProductType"), None).await?;
            if !product
                .as_string()
                .is_some_and(|value| value.starts_with("iPhone"))
            {
                return Ok(None);
            }
            let pairing = provider.get_pairing_file().await?;
            lockdown.start_session(&pairing).await?;
            let udid = lockdown.get_value(Some("UniqueDeviceID"), None).await?;
            let Some(udid) = udid.as_string().filter(|id| {
                id.len() >= 24
                    && id.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
                    && same_udid(id, &device.udid)
            }) else {
                return Ok(None);
            };
            let mut proxy = InstallationProxyClient::connect(&provider).await?;
            let apps = proxy.get_apps(Some("User"), None).await?;
            Ok::<_, idevice::IdeviceError>(Some(Phone {
                udid: udid.into(),
                installed_bundles: apps.into_keys().collect(),
            }))
        })
        .await;
        match result {
            Ok(Ok(Some(phone))) => phones.push(phone),
            Ok(Ok(None)) => {}
            _ => preflight_failed = true,
        }
    }
    if phones.is_empty() {
        return Err(if preflight_failed {
            Failure::DevicePreflight
        } else {
            Failure::NoDevice
        });
    }
    Ok(phones)
}

fn personal_team(team: &DeveloperTeam) -> bool {
    if team.team_id.len() < 5
        || !team.team_id.bytes().all(|b| b.is_ascii_alphanumeric())
        || team
            .status
            .as_deref()
            .is_some_and(|s| !s.eq_ignore_ascii_case("active"))
    {
        return false;
    }
    if let Some(kind) = team.team_type.as_ref().and_then(Value::as_unsigned_integer) {
        return kind == 3;
    }
    match team
        .r#type
        .as_deref()
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("personal team" | "free provisioning" | "free" | "personal") => true,
        Some("individual") => {
            // The legacy endpoint also uses Individual for paid memberships.
            let memberships = team.memberships.as_ref().and_then(Value::as_array);
            if let Some([membership]) = memberships.map(Vec::as_slice) {
                return membership
                    .as_dictionary()
                    .and_then(|record| record.get("name"))
                    .and_then(Value::as_string)
                    .is_some_and(|name| name.to_ascii_lowercase().contains("free"));
            }
            false
        }
        None => team
            .name
            .as_deref()
            .is_some_and(|name| name.eq_ignore_ascii_case("Personal Team")),
        _ => false,
    }
}

fn private_directory(home: &Path) -> Result<(PathBuf, File), Failure> {
    let path = home.join("Library/Application Support/Parrot/installer");
    fs::create_dir_all(path.parent().ok_or(Failure::LocalStorage)?)
        .map_err(|_| Failure::LocalStorage)?;
    if let Err(error) = DirBuilder::new().mode(0o700).create(&path)
        && error.kind() != io::ErrorKind::AlreadyExists
    {
        return Err(Failure::LocalStorage);
    }
    let directory = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW_ANY)
        .open(&path)
        .map_err(|_| Failure::LocalStorage)?;
    let metadata = directory.metadata().map_err(|_| Failure::LocalStorage)?;
    // SAFETY: geteuid requires no arguments or preconditions.
    if metadata.uid() != unsafe { libc::geteuid() } || metadata.mode() & 0o777 != 0o700 {
        return Err(Failure::LocalStorage);
    }
    // SAFETY: the descriptor is live and the lock lasts until the File is dropped.
    if unsafe { libc::flock(directory.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        let error = io::Error::last_os_error();
        return Err(if error.kind() == io::ErrorKind::WouldBlock {
            Failure::Busy
        } else {
            Failure::LocalStorage
        });
    }
    Ok((path, directory))
}

fn portal_limit(error: &Report, quota: Failure) -> bool {
    error.iter_reports().any(|node| {
        let Some(SideloadError::DeveloperError(code, message)) =
            node.downcast_current_context::<SideloadError>()
        else {
            return false;
        };
        let message = message.to_ascii_lowercase();
        let limit = ["maximum", "limit", "quota", "too many"]
            .iter()
            .any(|word| message.contains(word));
        match quota {
            Failure::CertificateLimit => *code == 7460 || limit && message.contains("certificat"),
            Failure::AppIdLimit => {
                *code == 9120
                    || (limit
                        || (message.contains("10")
                            && (message.contains("7 day") || message.contains("week"))))
                        && (message.contains("app id")
                            || message.contains("app identifier")
                            || message.contains("bundle id"))
            }
            Failure::DeviceLimit => limit && message.contains("device"),
            _ => false,
        }
    })
}

async fn ensure_device(
    session: &mut DeveloperSession,
    team: &DeveloperTeam,
    udid: &str,
) -> Result<(), Failure> {
    let listed = session
        .list_devices(team, None)
        .await
        .map_err(|_| Failure::Portal)?;
    if listed.iter().any(|d| same_udid(&d.device_number, udid)) {
        return Ok(());
    }
    consent(&format!(
        "Apple will register iPhone {} as “Parrot iPhone” on Personal Team {}.",
        mask(udid, 4),
        mask(&team.team_id, 2)
    ))?;
    let created = session.add_device(team, "Parrot iPhone", udid, None).await;
    if let Ok(device) = &created
        && same_udid(&device.device_number, udid)
    {
        return Ok(());
    }
    // Reconcile every uncertain result, including timeouts and already-registered responses.
    if session
        .list_devices(team, None)
        .await
        .is_ok_and(|devices| devices.iter().any(|d| same_udid(&d.device_number, udid)))
    {
        return Ok(());
    }
    if created
        .as_ref()
        .is_err_and(|error| portal_limit(error, Failure::DeviceLimit))
    {
        return Err(Failure::DeviceLimit);
    }
    Err(Failure::Unconfirmed)
}

fn find_app_id(apps: &[AppId], bundle: &str, now: SystemTime) -> Option<AppId> {
    apps.iter()
        .find(|app| {
            app.identifier == bundle
                && app
                    .expiration_date
                    .is_none_or(|date| SystemTime::from(date) > now)
        })
        .cloned()
}

async fn ensure_app_id(
    session: &mut DeveloperSession,
    team: &DeveloperTeam,
    bundle: &str,
    masked_bundle: &str,
) -> Result<AppId, Failure> {
    let listed = session.list_app_ids(team, None).await.map_err(|error| {
        if portal_limit(&error, Failure::AppIdLimit) {
            Failure::AppIdLimit
        } else {
            Failure::Portal
        }
    })?;
    if let Some(app) = find_app_id(&listed.app_ids, bundle, SystemTime::now()) {
        return Ok(app);
    }
    if listed
        .available_quantity
        .is_some_and(|quantity| quantity <= 0)
    {
        return Err(Failure::AppIdLimit);
    }
    consent(&format!(
        "Apple will register App ID {masked_bundle} as “Parrot Phone” with no additional capabilities."
    ))?;
    let created = session.add_app_id(team, "Parrot Phone", bundle, None).await;
    if let Ok(app) = &created
        && app.identifier == bundle
    {
        return Ok(app.clone());
    }
    if let Ok(listed) = session.list_app_ids(team, None).await
        && let Some(app) = find_app_id(&listed.app_ids, bundle, SystemTime::now())
    {
        return Ok(app);
    }
    if created
        .as_ref()
        .is_err_and(|error| portal_limit(error, Failure::AppIdLimit))
    {
        return Err(Failure::AppIdLimit);
    }
    Err(Failure::Unconfirmed)
}

struct SigningIdentity {
    der: Vec<u8>,
    serial: String,
    created: bool,
}

struct KeychainSigner {
    key: SecKey,
    public: Vec<u8>,
}

impl KeychainSigner {
    fn generate() -> Result<Self, Failure> {
        let private =
            RsaPrivateKey::new(&mut rand::rngs::OsRng, 2048).map_err(|_| Failure::Keychain)?;
        let pkcs1 = private.to_pkcs1_der().map_err(|_| Failure::Keychain)?;
        let data = CFData::from_buffer(pkcs1.as_bytes());
        // SAFETY: these Security.framework constants are initialized CFStrings.
        let attributes = unsafe {
            CFDictionary::from_CFType_pairs(&[
                (
                    CFString::wrap_under_get_rule(kSecAttrKeyType),
                    CFString::wrap_under_get_rule(kSecAttrKeyTypeRSA),
                ),
                (
                    CFString::wrap_under_get_rule(kSecAttrKeyClass),
                    CFString::wrap_under_get_rule(kSecAttrKeyClassPrivate),
                ),
            ])
        };
        // SAFETY: the data and attributes are live CF objects. The error out-pointer is optional.
        let key = unsafe {
            SecKeyCreateWithData(
                data.as_concrete_TypeRef(),
                attributes.as_concrete_TypeRef(),
                std::ptr::null_mut(),
            )
        };
        if key.is_null() {
            return Err(Failure::Keychain);
        }
        // SAFETY: SecKeyCreateWithData returned a non-null, owned SecKeyRef.
        Self::new(unsafe { SecKey::wrap_under_create_rule(key) })
    }

    fn new(key: SecKey) -> Result<Self, Failure> {
        let public = key
            .public_key()
            .and_then(|key| key.external_representation())
            .ok_or(Failure::Keychain)?
            .bytes()
            .to_vec();
        Ok(Self { key, public })
    }

    fn csr(&self) -> Result<String, Failure> {
        let mut params = CertificateParams::default();
        params
            .distinguished_name
            .push(DnType::CommonName, "Parrot Installer");
        params
            .serialize_request(self)
            .and_then(|request| request.pem())
            .map_err(|_| Failure::Keychain)
    }
}

impl AsRef<[u8]> for KeychainSigner {
    fn as_ref(&self) -> &[u8] {
        &self.public
    }
}

impl PublicKeyData for KeychainSigner {
    fn der_bytes(&self) -> &[u8] {
        &self.public
    }
    fn algorithm(&self) -> &'static rcgen::SignatureAlgorithm {
        &PKCS_RSA_SHA256
    }
}

impl SigningKey for KeychainSigner {
    fn sign(&self, msg: &[u8]) -> Result<Vec<u8>, rcgen::Error> {
        self.key
            .create_signature(Algorithm::RSASignatureMessagePKCS1v15SHA256, msg)
            .map_err(|_| rcgen::Error::RemoteKeyError)
    }
}

fn keychain_items(query: &ItemSearchOptions) -> Result<Vec<SearchResult>, Failure> {
    match query.search() {
        Ok(items) => Ok(items),
        Err(error) if error.code() == NOT_FOUND => Ok(Vec::new()),
        Err(_) => Err(Failure::Keychain),
    }
}

fn certificate_public_key(cert: &Certificate) -> Option<&[u8]> {
    cert.tbs_certificate
        .subject_public_key_info
        .subject_public_key
        .as_bytes()
}

fn matching_certificate<'a>(
    certificates: &'a [DevelopmentCertificate],
    public_keys: &[impl AsRef<[u8]>],
    now: SystemTime,
) -> Option<(&'a DevelopmentCertificate, Certificate)> {
    certificates.iter().find_map(|entry| {
        let cert = Certificate::from_der(entry.cert_content.as_ref()?.as_ref()).ok()?;
        let validity = &cert.tbs_certificate.validity;
        if validity.not_before.to_system_time() > now
            || validity.not_after.to_system_time() <= now
            || entry.status.as_deref().is_some_and(|s| {
                ["revoked", "expired", "invalid", "inactive"]
                    .iter()
                    .any(|status| s.eq_ignore_ascii_case(status))
            })
        {
            return None;
        }
        let public = certificate_public_key(&cert)?;
        public_keys
            .iter()
            .any(|key| key.as_ref() == public)
            .then_some((entry, cert))
    })
}

fn store_identity(
    keychain: &SecKeychain,
    label: &str,
    entry: &DevelopmentCertificate,
    cert: &Certificate,
    created: bool,
) -> Result<SigningIdentity, Failure> {
    let der = entry
        .cert_content
        .as_ref()
        .ok_or(Failure::Keychain)?
        .as_ref()
        .to_vec();
    let certificate = SecCertificate::from_der(&der).map_err(|_| Failure::Keychain)?;
    let mut add = ItemAddOptions::new(ItemAddValue::Ref(AddRef::Certificate(certificate)));
    add.set_location(Location::FileKeychain(keychain.clone()));
    add.set_label(label);
    if let Err(error) = add.add()
        && error.code() != DUPLICATE_ITEM
    {
        return Err(Failure::Keychain);
    }
    let mut query = ItemSearchOptions::new();
    query
        .keychains(std::slice::from_ref(keychain))
        .class(ItemClass::identity())
        .load_refs(true)
        .limit(security_framework::item::Limit::All);
    let has_identity = keychain_items(&query)?.iter().any(|item| {
        matches!(item, SearchResult::Ref(Reference::Identity(identity))
            if identity.certificate().is_ok_and(|local| local.to_der() == der)
                && identity.private_key().is_ok_and(|key| key.create_signature(
                    Algorithm::RSASignatureMessagePKCS1v15SHA256, b"Parrot Installer key access check"
                ).is_ok()))
    });
    if !has_identity {
        return Err(Failure::Keychain);
    }
    let serial = cert
        .tbs_certificate
        .serial_number
        .as_bytes()
        .iter()
        .map(|byte| format!("{byte:02X}"))
        .collect::<String>();
    Ok(SigningIdentity {
        der,
        serial,
        created,
    })
}

fn certificate_name(value: Option<&str>, sensitive: &[&str]) -> String {
    let Some(value) = value else {
        return "Unknown".into();
    };
    let lower = value.to_ascii_lowercase();
    let without_hyphens = lower.replace('-', "");
    if value.chars().any(char::is_control)
        || value.contains('@')
        || sensitive.iter().any(|id| {
            let id = id.to_ascii_lowercase();
            !id.is_empty()
                && (lower.contains(&id)
                    || (id.len() >= 24 && without_hyphens.contains(&id.replace('-', ""))))
        })
    {
        return "[redacted]".into();
    }
    value.chars().take(100).collect()
}

fn certificate_tool(cert: &DevelopmentCertificate) -> &'static str {
    let name = format!(
        "{} {}",
        cert.name.as_deref().unwrap_or_default(),
        cert.machine_name.as_deref().unwrap_or_default()
    )
    .to_ascii_lowercase();
    ["iloader", "altstore", "sidestore", "xcode"]
        .into_iter()
        .find(|tool| name.contains(tool))
        .unwrap_or("unknown")
}

async fn offer_revocation(
    session: &mut DeveloperSession,
    team: &DeveloperTeam,
    certificates: &[DevelopmentCertificate],
    sensitive: &[&str],
) -> Result<(), Failure> {
    eprintln!("{}", Failure::CertificateLimit.message());
    let mut redactions = sensitive.to_vec();
    redactions.extend(
        certificates
            .iter()
            .filter_map(|c| c.serial_number.as_deref()),
    );
    for (index, cert) in certificates.iter().enumerate() {
        eprintln!(
            "{}. {} / {} / serial {} / expires {} / tool by name: {}",
            index + 1,
            certificate_name(cert.name.as_deref(), &redactions),
            certificate_name(cert.machine_name.as_deref(), &redactions),
            cert.serial_number
                .as_deref()
                .map(|s| mask(s, 4))
                .unwrap_or_else(|| "unknown".into()),
            cert.expiration_date
                .map(|date| date.to_xml_format())
                .unwrap_or_else(|| "unknown".into()),
            certificate_tool(cert)
        );
    }
    eprintln!("Revoking a certificate may stop apps signed with it from running.");
    let index = select(certificates.len()).map_err(|_| Failure::CertificateLimit)?;
    let cert = &certificates[index];
    let serial = cert
        .serial_number
        .as_deref()
        .filter(|serial| !serial.is_empty())
        .ok_or(Failure::CertificateLimit)?;
    consent(&format!(
        "Apple will revoke certificate {} ({}, serial {}) on Personal Team {}.",
        index + 1,
        certificate_name(cert.name.as_deref(), &redactions),
        mask(serial, 4),
        mask(&team.team_id, 2)
    ))
    .map_err(|error| {
        if error == Failure::Cancelled {
            Failure::CertificateLimit
        } else {
            error
        }
    })?;
    if session
        .revoke_development_cert(team, serial, None)
        .await
        .is_err()
    {
        let listed = session
            .list_ios_certs(team)
            .await
            .map_err(|_| Failure::Unconfirmed)?;
        if listed
            .iter()
            .any(|c| c.serial_number.as_deref() == Some(serial))
        {
            return Err(Failure::Unconfirmed);
        }
    }
    Ok(())
}

async fn ensure_certificate(
    session: &mut DeveloperSession,
    team: &DeveloperTeam,
    home: &Path,
    sensitive: &[&str],
) -> Result<SigningIdentity, Failure> {
    let keychain = SecKeychain::open(home.join("Library/Keychains/login.keychain-db"))
        .map_err(|_| Failure::Keychain)?;
    let label = format!("Parrot Installer ({})", mask(&team.team_id, 2));
    // The digest scopes private-key searches when two masked team IDs look alike.
    let key_label = format!("{label} {:x}", Sha256::digest(team.team_id.as_bytes()));
    let mut query = ItemSearchOptions::new();
    query
        .keychains(std::slice::from_ref(&keychain))
        .class(ItemClass::key())
        .key_class(KeyClass::private())
        .label(&key_label)
        .load_refs(true)
        .limit(security_framework::item::Limit::All);
    let mut keys = keychain_items(&query)?
        .into_iter()
        .map(|item| match item {
            SearchResult::Ref(Reference::Key(key)) => KeychainSigner::new(key),
            _ => Err(Failure::Keychain),
        })
        .collect::<Result<Vec<_>, _>>()?;
    let certificates = session
        .list_ios_certs(team)
        .await
        .map_err(|_| Failure::Portal)?;
    if let Some((entry, cert)) = matching_certificate(&certificates, &keys, SystemTime::now()) {
        return store_identity(&keychain, &label, entry, &cert, false);
    }

    consent(&format!(
        "Apple will issue a new iOS development certificate named “{label}” for this Mac."
    ))?;
    // A key without a previously issued certificate can be left by an interrupted request.
    // Keep it available for reconciliation. Rotate a key that already had a certificate.
    let mut issued = ItemSearchOptions::new();
    issued
        .keychains(std::slice::from_ref(&keychain))
        .class(ItemClass::certificate())
        .label(&label)
        .load_refs(true)
        .limit(security_framework::item::Limit::All);
    let mut issued = keychain_items(&issued)?
        .into_iter()
        .map(|item| match item {
            SearchResult::Ref(Reference::Certificate(cert)) => {
                Certificate::from_der(&cert.to_der()).map_err(|_| Failure::Keychain)
            }
            _ => Err(Failure::Keychain),
        })
        .collect::<Result<Vec<_>, _>>()?;
    issued.extend(
        certificates
            .iter()
            .filter_map(|entry| Certificate::from_der(entry.cert_content.as_ref()?.as_ref()).ok()),
    );
    let pending = keys.iter().position(|key| {
        !issued
            .iter()
            .any(|cert| certificate_public_key(cert) == Some(key.as_ref()))
    });
    let signer = if let Some(index) = pending {
        &keys[index]
    } else {
        // Persist the key before making the request so a timeout or crash can be reconciled.
        let signer = KeychainSigner::generate()?;
        let mut add = ItemAddOptions::new(ItemAddValue::Ref(AddRef::Key(signer.key.clone())));
        add.set_location(Location::FileKeychain(keychain.clone()));
        add.set_label(&key_label);
        add.add().map_err(|_| Failure::Keychain)?;
        // Confirm the recovery lookup can find this key before submitting the CSR.
        let persisted = keychain_items(&query)?
            .into_iter()
            .find_map(|item| {
                let SearchResult::Ref(Reference::Key(key)) = item else {
                    return None;
                };
                KeychainSigner::new(key)
                    .ok()
                    .filter(|saved| saved.public == signer.public)
            })
            .ok_or(Failure::Keychain)?;
        keys.push(persisted);
        keys.last().ok_or(Failure::Keychain)?
    };
    let csr = signer.csr()?;
    let mut submitted = session
        .submit_development_csr(team, csr.clone(), label.clone(), None)
        .await;
    if submitted
        .as_ref()
        .is_err_and(|error| portal_limit(error, Failure::CertificateLimit))
    {
        let listed = session
            .list_ios_certs(team)
            .await
            .map_err(|_| Failure::Portal)?;
        if let Some((entry, cert)) = matching_certificate(&listed, &keys, SystemTime::now()) {
            return store_identity(&keychain, &label, entry, &cert, false);
        }
        offer_revocation(session, team, &listed, sensitive).await?;
        consent(&format!(
            "Apple will issue a new iOS development certificate named “{label}” for this Mac."
        ))?;
        submitted = session
            .submit_development_csr(team, csr, label.clone(), None)
            .await;
    }
    let listed = session
        .list_ios_certs(team)
        .await
        .map_err(|_| Failure::Unconfirmed)?;
    if let Some((entry, cert)) = matching_certificate(&listed, &keys, SystemTime::now()) {
        return store_identity(&keychain, &label, entry, &cert, true);
    }
    if submitted
        .as_ref()
        .is_err_and(|error| portal_limit(error, Failure::CertificateLimit))
    {
        return Err(Failure::CertificateLimit);
    }
    Err(Failure::Unconfirmed)
}

fn verify_profile(
    plist: &Dictionary,
    team: &str,
    bundle: &str,
    udid: &str,
    certificate: &[u8],
    now: SystemTime,
) -> Result<plist::Date, Failure> {
    let values = |key| {
        plist
            .get(key)
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or_default()
    };
    let entitlements = plist
        .get("Entitlements")
        .and_then(Value::as_dictionary)
        .ok_or(Failure::Profile)?;
    let entitlement = |key| entitlements.get(key).and_then(Value::as_string);
    let valid_identity = values("ApplicationIdentifierPrefix")
        .iter()
        .filter_map(Value::as_string)
        .any(|prefix| {
            !prefix.is_empty()
                && entitlement("application-identifier") == Some(&format!("{prefix}.{bundle}"))
        });
    let expiry = plist
        .get("ExpirationDate")
        .and_then(Value::as_date)
        .ok_or(Failure::Profile)?;
    if !values("TeamIdentifier")
        .iter()
        .any(|value| value.as_string() == Some(team))
        || entitlement("com.apple.developer.team-identifier").is_some_and(|id| id != team)
        || !valid_identity
        || !values("ProvisionedDevices")
            .iter()
            .filter_map(Value::as_string)
            .any(|id| same_udid(id, udid))
        || !values("DeveloperCertificates")
            .iter()
            .any(|value| value.as_data() == Some(certificate))
        || entitlements
            .get("get-task-allow")
            .and_then(Value::as_boolean)
            != Some(true)
        || SystemTime::from(expiry) <= now
    {
        return Err(Failure::Profile);
    }
    Ok(expiry)
}

fn save_profile(directory: &Path, team: &str, udid: &str, bytes: &[u8]) -> Result<(), Failure> {
    let fingerprint =
        Sha256::digest(format!("{team}/{}", udid.to_ascii_lowercase().replace('-', "")).as_bytes());
    let path = directory.join(format!("{fingerprint:x}.mobileprovision"));
    let mut file = tempfile::Builder::new()
        .permissions(fs::Permissions::from_mode(0o600))
        .tempfile_in(directory)
        .map_err(|_| Failure::LocalStorage)?;
    file.as_file()
        .set_permissions(fs::Permissions::from_mode(0o600))
        .and_then(|()| file.write_all(bytes))
        .and_then(|()| file.as_file().sync_all())
        .map_err(|_| Failure::LocalStorage)?;
    file.persist(path).map_err(|_| Failure::LocalStorage)?;
    Ok(())
}

async fn provision(
    phone: Phone,
    session: &mut DeveloperSession,
    redaction_email: &str,
    home: &Path,
    directory: &Path,
) -> Result<(), Failure> {
    let teams = session.list_teams().await.map_err(|_| Failure::Portal)?;
    let eligible: Vec<_> = teams.iter().filter(|team| personal_team(team)).collect();
    let team = match eligible.as_slice() {
        [] => return Err(Failure::NoPersonalTeam),
        [team] => *team,
        teams => {
            for (index, team) in teams.iter().enumerate() {
                eprintln!("{}. Personal Team {}", index + 1, mask(&team.team_id, 2));
            }
            teams[select(teams.len())?]
        }
    };
    let masked_team = mask(&team.team_id, 2);
    let masked_udid = mask(&phone.udid, 4);
    let bundle = format!("{BUNDLE_PREFIX}{}", team.team_id);
    let masked_bundle = format!("{BUNDLE_PREFIX}{masked_team}");
    eprintln!("Personal Team {masked_team}");
    if phone
        .installed_bundles
        .iter()
        .any(|id| id == &bundle || id.starts_with(BUNDLE_PREFIX))
    {
        eprintln!(
            "A possible Parrot install is already on this iPhone. This probe leaves installed apps untouched."
        );
    }

    ensure_device(session, team, &phone.udid).await?;
    let mut sensitive = vec![redaction_email, &phone.udid];
    sensitive.extend(teams.iter().map(|team| team.team_id.as_str()));
    let identity = ensure_certificate(session, team, home, &sensitive).await?;
    let app = ensure_app_id(session, team, &bundle, &masked_bundle).await?;
    consent(&format!(
        "Apple will issue or refresh the development profile for {masked_bundle} on Personal Team {masked_team}."
    ))?;
    let profile = session
        .download_team_provisioning_profile(team, &app, None)
        .await
        .map_err(|_| Failure::Portal)?;
    let bytes = profile.encoded_profile.as_ref();
    let parsed = ProvisioningProfile::parse(bytes).map_err(|_| Failure::Profile)?;
    let expiry = verify_profile(
        parsed.plist(),
        &team.team_id,
        &bundle,
        &phone.udid,
        &identity.der,
        SystemTime::now(),
    )?;
    save_profile(directory, &team.team_id, &phone.udid, bytes)?;

    println!("Personal Team {masked_team}\nUSB iPhone {masked_udid}\nBundle ID {masked_bundle}");
    println!(
        "Development certificate {} (serial {})",
        if identity.created {
            "created"
        } else {
            "reused"
        },
        mask(&identity.serial, 4)
    );
    println!("Profile expiry {}", expiry.to_xml_format());
    println!("Step 2 complete — nothing installed yet.");
    Ok(())
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    std::panic::set_hook(Box::new(|_| {
        eprintln!("other — The provision probe could not complete.")
    }));
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(()) => ExitCode::FAILURE,
    }
}

async fn run() -> Result<(), ()> {
    let report = |failure: Failure| {
        eprintln!("{}", failure.message());
    };
    if !io::stdin().is_terminal() || !io::stderr().is_terminal() {
        return Err(report(Failure::Terminal));
    }
    auth::initialize_tls().map_err(|error| eprintln!("{error}"))?;
    let mut phones = discover_phones().await.map_err(report)?;
    let index = if phones.len() == 1 {
        0
    } else {
        for (index, phone) in phones.iter().enumerate() {
            eprintln!("{}. USB iPhone {}", index + 1, mask(&phone.udid, 4));
        }
        select(phones.len()).map_err(report)?
    };
    let phone = phones.swap_remove(index);
    eprintln!("USB iPhone {}", mask(&phone.udid, 4));
    let home = env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or_else(|| report(Failure::LocalStorage))?;
    let (directory, _lock) = private_directory(&home).map_err(report)?;
    let (mut session, email) = auth::sign_in().await.map_err(|error| error.print(false))?;
    provision(phone, &mut session, &email, &home, &directory)
        .await
        .map_err(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn date(value: &str) -> plist::Date {
        plist::Date::from_xml_format(value).unwrap()
    }

    #[test]
    fn identifiers_are_masked_without_splitting_unicode() {
        assert_eq!(mask("123456789A", 2), "12…9A");
        assert_eq!(mask("00008030-0012345600001A2B", 4), "0000…1A2B");
        assert_eq!(mask("ABCD", 2), "…");
        assert_eq!(mask("ABéFGHI", 2), "…");
        assert_eq!(mask("AB\x1b[31m", 2), "…");
        assert_eq!(
            certificate_name(Some("Xcode person@example.invalid"), &[]),
            "[redacted]"
        );
        assert_eq!(
            certificate_name(Some("Certificate 123456789A"), &["123456789A"]),
            "[redacted]"
        );
    }

    #[test]
    fn device_ids_match_across_case_and_separator_formats() {
        assert!(same_udid(
            "00008030-0012345600001A2B",
            "000080300012345600001a2b"
        ));
        assert!(!same_udid(
            "00008030-0012345600001A2B",
            "00008030-0012345600001A2C"
        ));
    }

    #[test]
    fn app_id_reconciliation_requires_exact_current_identifier() {
        let make_app = |identifier: &str, expires| AppId {
            identifier: identifier.into(),
            app_id_id: identifier.into(),
            name: "Parrot Phone".into(),
            features: Dictionary::new(),
            expiration_date: expires,
        };
        let bundle = "app.parrot.ParrotPhone.TEAM123456";
        let now = date("2026-12-08T00:00:00Z").into();
        let apps = [
            make_app(bundle, Some(date("2026-12-07T00:00:00Z"))),
            make_app("app.parrot.ParrotPhone.*", None),
            make_app("app.parrot.ParrotPhone.OTHER12345", None),
            make_app(bundle, Some(date("2026-12-09T00:00:00Z"))),
        ];
        assert!(find_app_id(&apps[..3], bundle, now).is_none());
        assert_eq!(find_app_id(&apps, bundle, now).unwrap().identifier, bundle);
    }

    #[test]
    fn certificate_reconciliation_uses_public_key_and_validity() {
        let key = rcgen::KeyPair::generate().unwrap();
        let cert = CertificateParams::default().self_signed(&key).unwrap();
        let entry = DevelopmentCertificate {
            cert_content: Some(cert.der().to_vec().into()),
            ..plist::from_value(&Value::Dictionary(Dictionary::new())).unwrap()
        };
        let entries = [entry];
        assert!(matching_certificate(&entries, &[key.der_bytes()], SystemTime::now()).is_some());
        assert!(matching_certificate(&entries, &[b"unrelated"], SystemTime::now()).is_none());
        assert!(
            matching_certificate(
                &entries,
                &[key.der_bytes()],
                date("4097-01-01T00:00:00Z").into()
            )
            .is_none()
        );
    }

    #[test]
    fn locally_generated_rsa_key_signs_a_valid_csr() {
        let signer = KeychainSigner::generate().unwrap();
        let csr = signer.csr().unwrap();
        use x509_cert::{
            der::{DecodePem, Encode},
            request::CertReq,
        };
        let csr = CertReq::from_pem(csr).unwrap();
        assert_eq!(
            csr.info.public_key.subject_public_key.as_bytes(),
            Some(signer.public.as_slice())
        );
        assert!(
            signer
                .key
                .public_key()
                .unwrap()
                .verify_signature(
                    Algorithm::RSASignatureMessagePKCS1v15SHA256,
                    &csr.info.to_der().unwrap(),
                    csr.signature.as_bytes().unwrap(),
                )
                .unwrap()
        );
    }

    #[test]
    fn personal_team_filter_rejects_paid_individual_teams() {
        let mut team = DeveloperTeam {
            team_id: "TEAM123456".into(),
            name: Some("Example Developer".into()),
            r#type: Some("Individual".into()),
            status: Some("active".into()),
            memberships: None,
            team_type: None,
        };
        assert!(!personal_team(&team));
        team.memberships = Some(Value::Array(vec![Value::Dictionary(
            Dictionary::from_iter([("name", Value::String("iOS Free Provisioning".into()))]),
        )]));
        assert!(personal_team(&team));
        team.status = Some("inactive".into());
        assert!(!personal_team(&team));
    }

    #[test]
    fn weekly_quota_uses_the_apple_code_even_when_the_message_is_localized() {
        let error = report!(SideloadError::DeveloperError(
            9120,
            "Quota hebdomadaire".into()
        ));
        assert!(portal_limit(&error.into(), Failure::AppIdLimit));
    }

    #[test]
    fn profile_storage_replaces_the_same_phone_file_with_private_permissions() {
        let directory = tempfile::tempdir().unwrap();
        let team = "TEAM123456";
        save_profile(
            directory.path(),
            team,
            "00008030-0012345600001A2B",
            b"first",
        )
        .unwrap();
        save_profile(
            directory.path(),
            team,
            "000080300012345600001a2b",
            b"second",
        )
        .unwrap();
        let paths: Vec<_> = fs::read_dir(directory.path())
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .collect();
        assert_eq!(paths.len(), 1);
        assert_eq!(paths[0].extension().unwrap(), "mobileprovision");
        assert_eq!(fs::read(&paths[0]).unwrap(), b"second");
        assert_eq!(fs::metadata(&paths[0]).unwrap().mode() & 0o777, 0o600);
    }

    #[test]
    fn profile_requires_exact_scope_and_a_development_entitlement() {
        let team = "TEAM123456";
        let bundle = "app.parrot.ParrotPhone.TEAM123456";
        let udid = "00008030-0012345600001A2B";
        let certificate = [1, 2, 3];
        let now = date("2026-12-08T00:00:00Z").into();
        let expiry = date("2026-12-09T00:00:00Z");
        let list = |value: &str| Value::Array(vec![Value::String(value.into())]);
        let entitlements = Dictionary::from_iter([
            (
                "application-identifier",
                Value::String(format!("OTHERPREFIX.{bundle}")),
            ),
            (
                "com.apple.developer.team-identifier",
                Value::String(team.into()),
            ),
            ("get-task-allow", Value::Boolean(true)),
        ]);
        let profile = Dictionary::from_iter([
            ("TeamIdentifier".into(), list(team)),
            ("ApplicationIdentifierPrefix".into(), list("OTHERPREFIX")),
            ("ProvisionedDevices".into(), list(udid)),
            (
                "DeveloperCertificates",
                Value::Array(vec![Value::Data(certificate.to_vec())]),
            ),
            ("ExpirationDate", Value::Date(expiry)),
            ("Entitlements", Value::Dictionary(entitlements)),
        ]);
        assert_eq!(
            verify_profile(&profile, team, bundle, udid, &certificate, now),
            Ok(expiry)
        );
        for field in profile.keys() {
            let mut incomplete = profile.clone();
            incomplete.remove(field);
            assert_eq!(
                verify_profile(&incomplete, team, bundle, udid, &certificate, now),
                Err(Failure::Profile)
            );
        }
        assert_eq!(
            verify_profile(&profile, team, "wrong.bundle", udid, &certificate, now),
            Err(Failure::Profile)
        );
        assert_eq!(
            verify_profile(&profile, team, bundle, udid, &[0], now),
            Err(Failure::Profile)
        );
        assert_eq!(
            verify_profile(&profile, team, bundle, udid, &certificate, expiry.into()),
            Err(Failure::Profile)
        );
    }
}
