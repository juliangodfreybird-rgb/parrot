use crate::auth;

use std::{
    cell::Cell,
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
use core_foundation::{
    array::CFArray,
    base::{CFType, CFTypeRef, TCFType},
    boolean::CFBoolean,
    data::CFData,
    dictionary::CFDictionary,
    error::CFError,
    number::CFNumber,
    string::{CFString, CFStringRef},
};
use idevice::{
    IdeviceError, IdeviceService,
    installation_proxy::InstallationProxyClient,
    lockdown::LockdownClient,
    provider::{IdeviceProvider, UsbmuxdProvider},
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdDevice},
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
use security_framework::{
    certificate::SecCertificate,
    item::{
        AddRef, ItemAddOptions, ItemAddValue, ItemClass, ItemSearchOptions, Location, Reference,
        SearchResult,
    },
    key::{Algorithm, SecKey},
    os::macos::keychain::SecKeychain,
};
use security_framework_sys::{
    item::{
        kSecAttrIsPermanent, kSecAttrKeyClass, kSecAttrKeyClassPrivate, kSecAttrKeySizeInBits,
        kSecAttrKeyType, kSecAttrKeyTypeRSA, kSecAttrLabel, kSecClass, kSecClassKey,
        kSecMatchLimit, kSecMatchLimitAll, kSecMatchSearchList, kSecPrivateKeyAttrs, kSecReturnRef,
        kSecUseKeychain, kSecValueRef,
    },
    key::{SecKeyCopyExternalRepresentation, SecKeyCreateRandomKey},
    keychain_item::{SecItemCopyMatching, SecItemDelete},
};
use sha2::{Digest, Sha256};
use tokio::time::{Instant, sleep_until, timeout_at};
use x509_cert::{
    Certificate,
    der::{Decode, DecodePem, Encode},
    request::CertReq,
};

#[link(name = "Security", kind = "framework")]
unsafe extern "C" {
    static kSecAttrIsExtractable: CFStringRef;
    static kSecAttrAccess: CFStringRef;
    fn SecTrustedApplicationCreateFromPath(path: *const libc::c_char, app: *mut CFTypeRef) -> i32;
    fn SecAccessCreate(
        label: CFStringRef,
        apps: core_foundation::array::CFArrayRef,
        access: *mut CFTypeRef,
    ) -> i32;
}

pub(crate) const BUNDLE_PREFIX: &str = "app.parrot.ParrotPhone.";
pub(crate) const NOT_FOUND: i32 = -25300;
const DUPLICATE_ITEM: i32 = -25299;
const INTERNAL_COMPONENT: i32 = -2070;
const DECODE_ERROR: i32 = -26275;
const SELFTEST_TAG: &[u8] = b"app.parrot.installer.selftest";
const SELFTEST_LABEL: &str = "Parrot Installer selftest";

// The cached security-framework-sys bindings omit this exported Security constant.
unsafe extern "C" {
    static kSecAttrApplicationTag: CFStringRef;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Failure {
    NoDevice,
    DevicePreflight,
    NoPersonalTeam,
    CertificateLimit,
    AppIdLimit,
    DeviceLimit,
    Keychain { step: &'static str, status: i32 },
    Profile,
    LocalStorage,
    Busy,
    Terminal,
    Cancelled,
    Portal,
    Unconfirmed,
}

impl Failure {
    pub(crate) fn keychain(step: &'static str, status: i32) -> Self {
        Self::Keychain { step, status }
    }

    pub(crate) fn message(self) -> std::borrow::Cow<'static, str> {
        match self {
            Self::NoDevice => "no_device — Connect your iPhone by USB, or make sure it’s unlocked and on the same Wi-Fi as this Mac.",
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
            Self::Keychain { step, status } => {
                return format!("keychain_error (step: {step}, OSStatus {status})").into();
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
        }.into()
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

pub(crate) fn consent(action: &str) -> Result<(), Failure> {
    eprintln!("{action}");
    if prompt("Type yes to proceed [default no]: ")? == "yes" {
        Ok(())
    } else {
        Err(Failure::Cancelled)
    }
}

pub(crate) fn select(count: usize) -> Result<usize, Failure> {
    prompt("Enter a number or press Return to cancel: ")?
        .parse::<usize>()
        .ok()
        .filter(|n| (1..=count).contains(n))
        .map(|n| n - 1)
        .ok_or(Failure::Cancelled)
}

pub(crate) fn mask(id: &str, edge: usize) -> String {
    if id.len() <= edge * 2 || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
        return "…".into();
    }
    format!("{}…{}", &id[..edge], &id[id.len() - edge..])
}

pub(crate) fn same_udid(a: &str, b: &str) -> bool {
    a.bytes()
        .filter(|&b| b != b'-')
        .map(|b| b.to_ascii_lowercase())
        .eq(b
            .bytes()
            .filter(|&b| b != b'-')
            .map(|b| b.to_ascii_lowercase()))
}

pub(crate) struct Phone {
    pub(crate) udid: String,
    pub(crate) connection: Connection,
    installed_bundles: Vec<String>,
}

pub(crate) fn valid_udid(id: &str) -> bool {
    let hex = |s: &str| s.bytes().all(|b| b.is_ascii_hexdigit());
    (id.len() == 40 && hex(id))
        || (id.len() == 25
            && id
                .split_once('-')
                .is_some_and(|(a, b)| a.len() == 8 && b.len() == 16 && hex(a) && hex(b)))
}

pub(crate) fn preferred_devices(mut devices: Vec<UsbmuxdDevice>) -> Vec<UsbmuxdDevice> {
    devices.retain(|d| {
        valid_udid(&d.udid) && matches!(d.connection_type, Connection::Usb | Connection::Network(_))
    });
    devices.sort_by_key(|d| d.connection_type != Connection::Usb);
    devices
}

pub(crate) fn installer_label(connection: &Connection) -> &'static str {
    if matches!(connection, Connection::Network(_)) {
        "Parrot Installer (network)"
    } else {
        "Parrot Installer"
    }
}

pub(crate) async fn inspect_phone(
    provider: &dyn IdeviceProvider,
    expected_udid: &str,
    connection: Connection,
) -> Result<Option<Phone>, IdeviceError> {
    let mut lockdown = LockdownClient::connect(provider).await?;
    let pairing = provider.get_pairing_file().await?;
    lockdown.start_session(&pairing).await?;
    let product = lockdown.get_value(Some("ProductType"), None).await?;
    if !product
        .as_string()
        .is_some_and(|value| value.starts_with("iPhone"))
    {
        return Ok(None);
    }
    let udid = lockdown.get_value(Some("UniqueDeviceID"), None).await?;
    let Some(udid) = udid
        .as_string()
        .filter(|id| valid_udid(id) && same_udid(id, expected_udid))
    else {
        return Ok(None);
    };
    let mut proxy = InstallationProxyClient::connect(provider).await?;
    let apps = proxy.get_apps(Some("User"), None).await?;
    Ok(Some(Phone {
        udid: udid.into(),
        connection,
        installed_bundles: apps.into_keys().collect(),
    }))
}

pub(crate) async fn discover_providers(
    target: Option<&(dyn Fn(&str) -> bool + Sync)>,
) -> Result<Vec<(Phone, UsbmuxdProvider)>, Failure> {
    let address = UsbmuxdAddr::UnixSocket(UsbmuxdAddr::SOCKET_FILE.into());
    poll_devices(
        &address,
        target,
        Instant::now() + Duration::from_secs(30),
        async || address.connect(1).await?.get_devices().await,
        async |provider: &UsbmuxdProvider, udid: &str, connection| {
            inspect_phone(provider, udid, connection).await
        },
    )
    .await
}

// Each ListDevices response is a snapshot. A network device can disappear
// before inspection and reappear later with a different usbmuxd device ID.
async fn poll_devices(
    address: &UsbmuxdAddr,
    target: Option<&(dyn Fn(&str) -> bool + Sync)>,
    deadline: Instant,
    mut list: impl AsyncFnMut() -> Result<Vec<UsbmuxdDevice>, IdeviceError>,
    mut inspect: impl AsyncFnMut(
        &UsbmuxdProvider,
        &str,
        Connection,
    ) -> Result<Option<Phone>, IdeviceError>,
) -> Result<Vec<(Phone, UsbmuxdProvider)>, Failure> {
    let mut failure = Failure::NoDevice;
    let mut failed_usb = Vec::new();
    while Instant::now() < deadline {
        let started = Instant::now();
        if let Ok(Ok(devices)) =
            timeout_at(deadline.min(started + Duration::from_secs(5)), list()).await
        {
            match inspect_devices(
                devices,
                address,
                target,
                deadline,
                &mut failed_usb,
                &mut inspect,
            )
            .await
            {
                Ok(phones) => return Ok(phones),
                Err(Failure::NoDevice) => {}
                Err(error) => failure = error,
            }
        }
        sleep_until(deadline.min(started + Duration::from_secs(1))).await;
    }
    Err(failure)
}

// Retain completed candidates if a later inspection exhausts the budget.
// Targeted scans stop at the first authenticated match.
async fn inspect_devices(
    devices: Vec<UsbmuxdDevice>,
    address: &UsbmuxdAddr,
    target: Option<&(dyn Fn(&str) -> bool + Sync)>,
    deadline: Instant,
    failed_usb: &mut Vec<String>,
    mut inspect: impl AsyncFnMut(
        &UsbmuxdProvider,
        &str,
        Connection,
    ) -> Result<Option<Phone>, IdeviceError>,
) -> Result<Vec<(Phone, UsbmuxdProvider)>, Failure> {
    let mut phones: Vec<(Phone, UsbmuxdProvider)> = Vec::new();
    let mut preflight_failed = false;
    for device in preferred_devices(devices) {
        if Instant::now() >= deadline {
            break;
        }
        if target.is_some_and(|matches| !matches(&device.udid))
            || phones
                .iter()
                .any(|(phone, _)| same_udid(&phone.udid, &device.udid))
        {
            continue;
        }
        let usb = device.connection_type == Connection::Usb;
        if !usb && target.is_none() {
            if phones
                .first()
                .is_some_and(|(phone, _)| phone.connection == Connection::Usb)
            {
                break;
            }
            if !failed_usb.is_empty()
                && !failed_usb
                    .iter()
                    .any(|failed| same_udid(failed, &device.udid))
            {
                continue;
            }
        }
        let provider =
            device.to_provider(address.clone(), installer_label(&device.connection_type));
        let result = timeout_at(
            deadline.min(Instant::now() + Duration::from_secs(10)),
            inspect(&provider, &device.udid, device.connection_type),
        )
        .await;
        match result {
            Ok(Ok(Some(phone))) => {
                phones.push((phone, provider));
                if target.is_some() {
                    break;
                }
            }
            Ok(Ok(None)) => {}
            _ => {
                preflight_failed = true;
                if usb
                    && !failed_usb
                        .iter()
                        .any(|failed| same_udid(failed, &device.udid))
                {
                    failed_usb.push(device.udid);
                }
            }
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

pub(crate) async fn discover_phones() -> Result<Vec<Phone>, Failure> {
    Ok(discover_providers(None)
        .await?
        .into_iter()
        .map(|(phone, _)| phone)
        .collect())
}

pub(crate) fn personal_team(team: &DeveloperTeam) -> bool {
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

pub(crate) fn private_directory(home: &Path) -> Result<(PathBuf, File), Failure> {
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
    interactive: bool,
) -> Result<(), Failure> {
    let listed = session
        .list_devices(team, None)
        .await
        .map_err(|_| Failure::Portal)?;
    if listed.iter().any(|d| same_udid(&d.device_number, udid)) {
        return Ok(());
    }
    if interactive {
        consent(&format!(
            "Apple will register iPhone {} as “Parrot iPhone” on Personal Team {}.",
            mask(udid, 4),
            mask(&team.team_id, 2)
        ))?;
    }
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
    interactive: bool,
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
    if interactive {
        consent(&format!(
            "Apple will register App ID {masked_bundle} as “Parrot Phone” with no additional capabilities."
        ))?;
    }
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

pub(crate) struct SigningIdentity {
    pub(crate) der: Vec<u8>,
    serial: String,
    created: bool,
}

struct KeychainSigner {
    key: SecKey,
    public_key: SecKey,
    public: Vec<u8>,
    signing_status: Cell<Option<i32>>,
}

fn security_error(step: &'static str, error: core_foundation::error::CFErrorRef) -> Failure {
    // A null result without a CFError has no native status to report.
    let status = if error.is_null() {
        INTERNAL_COMPONENT
    } else {
        // SAFETY: Security returned an owned CFError through its error out-parameter.
        unsafe { CFError::wrap_under_create_rule(error) }.code() as i32
    };
    Failure::keychain(step, status)
}

fn signing_access(label: &str) -> Result<CFType, Failure> {
    let mut trusted = Vec::new();
    // SAFETY: null identifies this helper and the other path is NUL terminated.
    unsafe {
        for path in [std::ptr::null(), c"/usr/bin/codesign".as_ptr()] {
            let mut app = std::ptr::null();
            let status = SecTrustedApplicationCreateFromPath(path, &mut app);
            if status != 0 || app.is_null() {
                return Err(Failure::keychain("trusted_signer", status));
            }
            trusted.push(CFType::wrap_under_create_rule(app));
        }
        let apps = CFArray::from_CFTypes(&trusted);
        let label = CFString::new(label);
        let mut access = std::ptr::null();
        let status = SecAccessCreate(
            label.as_concrete_TypeRef(),
            apps.as_concrete_TypeRef(),
            &mut access,
        );
        if status != 0 || access.is_null() {
            return Err(Failure::keychain("signer_access", status));
        }
        Ok(CFType::wrap_under_create_rule(access))
    }
}

fn generate_key(keychain: &SecKeychain, tag: &[u8], label: &str) -> Result<SecKey, Failure> {
    let access = signing_access(label)?;
    // SAFETY: the keys and constant values below are initialized Security CFStrings.
    let attributes = unsafe {
        let private = CFDictionary::from_CFType_pairs(&[
            (CFString::wrap_under_get_rule(kSecAttrAccess), access),
            (
                CFString::wrap_under_get_rule(kSecAttrIsExtractable),
                CFBoolean::false_value().as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecAttrIsPermanent),
                CFBoolean::true_value().as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecAttrLabel),
                CFString::new(label).as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecAttrApplicationTag),
                CFData::from_buffer(tag).as_CFType(),
            ),
        ]);
        CFDictionary::from_CFType_pairs(&[
            (
                CFString::wrap_under_get_rule(kSecAttrKeyType),
                CFString::wrap_under_get_rule(kSecAttrKeyTypeRSA).as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecAttrKeySizeInBits),
                CFNumber::from(2048).as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecPrivateKeyAttrs),
                private.as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecUseKeychain),
                keychain.as_CFType(),
            ),
        ])
    };
    let mut error = std::ptr::null_mut();
    // SAFETY: the dictionary is live and the error out-pointer is writable.
    let key = unsafe { SecKeyCreateRandomKey(attributes.as_concrete_TypeRef(), &mut error) };
    if key.is_null() {
        return Err(security_error("generate_private_key", error));
    }
    // SAFETY: a successful Create call returns an owned SecKeyRef.
    Ok(unsafe { SecKey::wrap_under_create_rule(key) })
}

fn tagged_keys(keychain: &SecKeychain, tag: &[u8]) -> Result<Vec<SecKey>, Failure> {
    let search_list = CFArray::from_CFTypes(std::slice::from_ref(keychain));
    // SAFETY: all Security constants below are initialized CFStrings.
    let query = unsafe {
        CFDictionary::from_CFType_pairs(&[
            (
                CFString::wrap_under_get_rule(kSecClass),
                CFString::wrap_under_get_rule(kSecClassKey).as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecAttrKeyClass),
                CFString::wrap_under_get_rule(kSecAttrKeyClassPrivate).as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecAttrKeyType),
                CFString::wrap_under_get_rule(kSecAttrKeyTypeRSA).as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecAttrApplicationTag),
                CFData::from_buffer(tag).as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecMatchSearchList),
                search_list.as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecReturnRef),
                CFBoolean::true_value().as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecMatchLimit),
                CFString::wrap_under_get_rule(kSecMatchLimitAll).as_CFType(),
            ),
        ])
    };
    let mut result: CFTypeRef = std::ptr::null();
    // SAFETY: the query is live and the result pointer is writable.
    match unsafe { SecItemCopyMatching(query.as_concrete_TypeRef(), &mut result) } {
        NOT_FOUND => return Ok(Vec::new()),
        0 if !result.is_null() => {}
        0 => return Err(Failure::keychain("find_private_keys", INTERNAL_COMPONENT)),
        status => return Err(Failure::keychain("find_private_keys", status)),
    }
    // SAFETY: SecItemCopyMatching transfers ownership of the non-null result.
    let result = unsafe { CFType::wrap_under_create_rule(result) };
    let items = result
        .downcast::<CFArray>()
        .ok_or(Failure::keychain("find_private_keys", INTERNAL_COMPONENT))?;
    items
        .iter()
        .map(|item| {
            // SAFETY: each array entry is a CF object retained by the array.
            let item = unsafe { CFType::wrap_under_get_rule(*item) };
            item.downcast::<SecKey>()
                .ok_or(Failure::keychain("find_private_keys", INTERNAL_COMPONENT))
        })
        .collect()
}

impl KeychainSigner {
    fn new(key: SecKey) -> Result<Self, Failure> {
        let public_key = key
            .public_key()
            .ok_or(Failure::keychain("copy_public_key", INTERNAL_COMPONENT))?;
        let mut error = std::ptr::null_mut();
        // SAFETY: the public key is live and the error out-pointer is writable.
        let public = unsafe {
            SecKeyCopyExternalRepresentation(public_key.as_concrete_TypeRef(), &mut error)
        };
        if public.is_null() {
            return Err(security_error("export_public_key", error));
        }
        // SAFETY: the successful Copy call returns an owned CFDataRef.
        let public = unsafe { CFData::wrap_under_create_rule(public) }.to_vec();
        Ok(Self {
            key,
            public_key,
            public,
            signing_status: Cell::new(None),
        })
    }

    fn generate_persistent(
        keychain: &SecKeychain,
        tag: &[u8],
        label: &str,
    ) -> Result<Self, Failure> {
        let key = generate_key(keychain, tag, label)?;
        Self::recover(keychain, tag, key)
    }

    fn recover(keychain: &SecKeychain, tag: &[u8], key: SecKey) -> Result<Self, Failure> {
        let signer = Self::new(key)?;
        // Confirm that a later run can recover this exact key before submitting a CSR.
        for key in tagged_keys(keychain, tag)? {
            let saved = Self::new(key)?;
            if saved.public == signer.public {
                return Ok(saved);
            }
        }
        Err(Failure::keychain(
            "recover_generated_private_key",
            NOT_FOUND,
        ))
    }

    fn csr(&self) -> Result<String, Failure> {
        let mut params = CertificateParams::default();
        params
            .distinguished_name
            .push(DnType::CommonName, "Parrot Installer");
        self.signing_status.set(None);
        params
            .serialize_request(self)
            .and_then(|request| request.pem())
            .map_err(|_| self.signing_failure("sign_csr", "build_csr"))
    }

    fn signing_failure(&self, sign_step: &'static str, build_step: &'static str) -> Failure {
        self.signing_status.get().map_or(
            Failure::keychain(build_step, INTERNAL_COMPONENT),
            |status| Failure::keychain(sign_step, status),
        )
    }

    fn verify_csr(&self, csr: &str) -> Result<(), Failure> {
        let decode = Failure::keychain("decode_csr", DECODE_ERROR);
        let csr = CertReq::from_pem(csr).map_err(|_| decode)?;
        if csr.info.public_key.subject_public_key.as_bytes() != Some(self.public.as_slice()) {
            return Err(Failure::keychain("match_csr_public_key", DECODE_ERROR));
        }
        let verified = self
            .public_key
            .verify_signature(
                Algorithm::RSASignatureMessagePKCS1v15SHA256,
                &csr.info.to_der().map_err(|_| decode)?,
                csr.signature.as_bytes().ok_or(decode)?,
            )
            .map_err(|error| Failure::keychain("verify_csr_signature", error.code() as i32))?;
        verified
            .then_some(())
            .ok_or(Failure::keychain("verify_csr_signature", DECODE_ERROR))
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
            .map_err(|error| {
                self.signing_status.set(Some(error.code() as i32));
                rcgen::Error::RemoteKeyError
            })
    }
}

fn keychain_items(
    query: &ItemSearchOptions,
    step: &'static str,
) -> Result<Vec<SearchResult>, Failure> {
    match query.search() {
        Ok(items) => Ok(items),
        Err(error) if error.code() == NOT_FOUND => Ok(Vec::new()),
        Err(error) => Err(Failure::keychain(step, error.code())),
    }
}

fn local_certificates(keychain: &SecKeychain, label: &str) -> Result<Vec<SecCertificate>, Failure> {
    let mut query = ItemSearchOptions::new();
    query
        .keychains(std::slice::from_ref(keychain))
        .class(ItemClass::certificate())
        .label(label)
        .load_refs(true)
        .limit(security_framework::item::Limit::All);
    keychain_items(&query, "find_local_certificates")?
        .into_iter()
        .map(|item| match item {
            SearchResult::Ref(Reference::Certificate(cert)) => Ok(cert),
            _ => Err(Failure::keychain(
                "find_local_certificates",
                INTERNAL_COMPONENT,
            )),
        })
        .collect()
}

pub(crate) fn certificate_public_key(cert: &Certificate) -> Option<&[u8]> {
    cert.tbs_certificate
        .subject_public_key_info
        .subject_public_key
        .as_bytes()
}

pub(crate) fn matching_certificate<'a>(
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

fn add_certificate(
    keychain: &SecKeychain,
    label: &str,
    der: &[u8],
) -> Result<SecCertificate, Failure> {
    let certificate = SecCertificate::from_der(der)
        .map_err(|error| Failure::keychain("decode_certificate", error.code()))?;
    let mut add = ItemAddOptions::new(ItemAddValue::Ref(AddRef::Certificate(certificate.clone())));
    add.set_location(Location::FileKeychain(keychain.clone()));
    add.set_label(label);
    if let Err(error) = add.add()
        && error.code() != DUPLICATE_ITEM
    {
        return Err(Failure::keychain("add_certificate", error.code()));
    }
    Ok(certificate)
}

pub(crate) fn verify_identity(
    keychain: &SecKeychain,
    certificate: &SecCertificate,
    public: &[u8],
) -> Result<(), Failure> {
    let der = certificate.to_der();
    let mut query = ItemSearchOptions::new();
    query
        .keychains(std::slice::from_ref(keychain))
        .class(ItemClass::identity())
        .load_refs(true)
        .limit(security_framework::item::Limit::All);
    // Security matches the stored certificate's public key hash to the key's application label.
    let identity = keychain_items(&query, "find_identity")?
        .into_iter()
        .find_map(|item| {
            let SearchResult::Ref(Reference::Identity(identity)) = item else {
                return None;
            };
            identity
                .certificate()
                .ok()
                .filter(|cert| cert.to_der() == der)
                .map(|_| identity)
        })
        .ok_or(Failure::keychain("find_identity", NOT_FOUND))?;
    let private_key = identity
        .private_key()
        .map_err(|error| Failure::keychain("copy_identity_private_key", error.code()))?;
    let signer = KeychainSigner::new(private_key)?;
    if signer.public != public {
        return Err(Failure::keychain("match_identity_public_key", DECODE_ERROR));
    }
    signer
        .key
        .create_signature(
            Algorithm::RSASignatureMessagePKCS1v15SHA256,
            b"Parrot Installer key access check",
        )
        .map_err(|error| Failure::keychain("sign_with_identity", error.code() as i32))?;
    Ok(())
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
        .ok_or(Failure::keychain("decode_certificate", DECODE_ERROR))?
        .as_ref()
        .to_vec();
    let public = certificate_public_key(cert).ok_or(Failure::keychain(
        "decode_certificate_public_key",
        DECODE_ERROR,
    ))?;
    let certificate = add_certificate(keychain, label, &der)?;
    verify_identity(keychain, &certificate, public)?;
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

fn certificate_tag(team: &str) -> String {
    format!("app.parrot.installer.{:x}", Sha256::digest(team.as_bytes()))
}

pub(crate) fn tagged_public_keys(
    keychain: &SecKeychain,
    team: &str,
) -> Result<Vec<Vec<u8>>, Failure> {
    tagged_keys(keychain, certificate_tag(team).as_bytes())?
        .into_iter()
        .map(|key| KeychainSigner::new(key).map(|signer| signer.public))
        .collect()
}

async fn ensure_certificate(
    session: &mut DeveloperSession,
    team: &DeveloperTeam,
    sensitive: &[&str],
    interactive: bool,
) -> Result<SigningIdentity, Failure> {
    // Use the file-based default keychain so the unsigned CLI and codesign can share
    // the identity through macOS keychain ACLs without a signed access-group entitlement.
    let keychain = SecKeychain::default()
        .map_err(|error| Failure::keychain("open_default_keychain", error.code()))?;
    let label = format!("Parrot Installer ({})", mask(&team.team_id, 2));
    let tag = certificate_tag(&team.team_id);
    let mut keys = tagged_keys(&keychain, tag.as_bytes())?
        .into_iter()
        .map(KeychainSigner::new)
        .collect::<Result<Vec<_>, _>>()?;
    let certificates = session
        .list_ios_certs(team)
        .await
        .map_err(|_| Failure::Portal)?;
    if let Some((entry, cert)) = matching_certificate(&certificates, &keys, SystemTime::now()) {
        return store_identity(&keychain, &label, entry, &cert, false);
    }

    if interactive {
        consent(&format!(
            "Apple will issue a new iOS development certificate named “{label}” for this Mac."
        ))?;
    }
    // A key without a previously issued certificate can be left by an interrupted request.
    // Keep it available for reconciliation. Rotate a key that already had a certificate.
    let mut issued = local_certificates(&keychain, &label)?
        .into_iter()
        .map(|cert| {
            Certificate::from_der(&cert.to_der())
                .map_err(|_| Failure::keychain("decode_local_certificate", DECODE_ERROR))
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
        keys.push(KeychainSigner::generate_persistent(
            &keychain,
            tag.as_bytes(),
            &label,
        )?);
        &keys[keys.len() - 1]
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
        if !interactive {
            return Err(Failure::CertificateLimit);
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

pub(crate) fn verify_profile(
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

pub(crate) fn profile_path(directory: &Path, team: &str, udid: &str) -> PathBuf {
    let fingerprint =
        Sha256::digest(format!("{team}/{}", udid.to_ascii_lowercase().replace('-', "")).as_bytes());
    directory.join(format!("{fingerprint:x}.mobileprovision"))
}

fn save_profile(directory: &Path, team: &str, udid: &str, bytes: &[u8]) -> Result<(), Failure> {
    let path = profile_path(directory, team, udid);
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

pub(crate) async fn prepare_install(
    session: &mut DeveloperSession,
    team: &DeveloperTeam,
    udid: &str,
    directory: &Path,
    sensitive: &[&str],
    interactive: bool,
) -> Result<(SigningIdentity, Vec<u8>, plist::Date), Failure> {
    let bundle = format!("{BUNDLE_PREFIX}{}", team.team_id);
    let masked_team = mask(&team.team_id, 2);
    let masked_bundle = format!("{BUNDLE_PREFIX}{masked_team}");
    ensure_device(session, team, udid, interactive).await?;
    let identity = ensure_certificate(session, team, sensitive, interactive).await?;
    let app = ensure_app_id(session, team, &bundle, &masked_bundle, interactive).await?;
    if interactive {
        consent(&format!(
            "Apple will issue or refresh the development profile for {masked_bundle} on Personal Team {masked_team}."
        ))?;
    }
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
        udid,
        &identity.der,
        SystemTime::now(),
    )?;
    save_profile(directory, &team.team_id, udid, bytes)?;

    Ok((identity, bytes.to_vec(), expiry))
}

async fn provision(
    phone: Phone,
    session: &mut DeveloperSession,
    redaction_email: &str,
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

    let mut sensitive = vec![redaction_email, &phone.udid];
    sensitive.extend(teams.iter().map(|team| team.team_id.as_str()));
    let (identity, _, expiry) =
        prepare_install(session, team, &phone.udid, directory, &sensitive, true).await?;

    println!("Personal Team {masked_team}\niPhone {masked_udid}\nBundle ID {masked_bundle}");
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

fn delete_selftest_item(
    keychain: &SecKeychain,
    item: &impl TCFType,
    step: &'static str,
) -> Result<(), Failure> {
    let search_list = CFArray::from_CFTypes(std::slice::from_ref(keychain));
    // SAFETY: the query keys are initialized Security CFStrings.
    let query = unsafe {
        CFDictionary::from_CFType_pairs(&[
            (
                CFString::wrap_under_get_rule(kSecValueRef),
                item.as_CFType(),
            ),
            (
                CFString::wrap_under_get_rule(kSecMatchSearchList),
                search_list.as_CFType(),
            ),
        ])
    };
    // SAFETY: the query is live and refers to an item in the selected keychain.
    match unsafe { SecItemDelete(query.as_concrete_TypeRef()) } {
        0 | NOT_FOUND => Ok(()),
        status => Err(Failure::keychain(step, status)),
    }
}

fn cleanup_selftest(keychain: &SecKeychain) -> Result<(), Failure> {
    // Try both cleanups even if the first one fails.
    let certificates = local_certificates(keychain, SELFTEST_LABEL).and_then(|certificates| {
        let mut result = Ok(());
        for cert in certificates {
            result = result.and(delete_selftest_item(
                keychain,
                &cert,
                "delete_selftest_certificate",
            ));
        }
        result?;
        if !local_certificates(keychain, SELFTEST_LABEL)?.is_empty() {
            return Err(Failure::keychain(
                "verify_selftest_certificate_deleted",
                INTERNAL_COMPONENT,
            ));
        }
        Ok(())
    });
    let keys = tagged_keys(keychain, SELFTEST_TAG).and_then(|keys| {
        let mut result = Ok(());
        for key in keys {
            result = result.and(delete_selftest_item(
                keychain,
                &key,
                "delete_selftest_private_key",
            ));
        }
        result?;
        if !tagged_keys(keychain, SELFTEST_TAG)?.is_empty() {
            return Err(Failure::keychain(
                "verify_selftest_private_key_deleted",
                INTERNAL_COMPONENT,
            ));
        }
        Ok(())
    });
    certificates.and(keys)
}

fn selftest_step<T>(name: &str, result: Result<T, Failure>) -> Result<T, Failure> {
    match &result {
        Ok(_) => println!("PASS {name} (OSStatus 0)"),
        Err(error) => eprintln!("FAIL {name} — {}", error.message()),
    }
    result
}

fn keychain_selftest() -> Result<(), Failure> {
    // Serialize runs using the same lock as provisioning because the self-test tag is fixed.
    let home = env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .ok_or(Failure::LocalStorage)?;
    let (_directory, _lock) = private_directory(&home)?;
    let keychain = selftest_step(
        "open default keychain",
        SecKeychain::default()
            .map_err(|error| Failure::keychain("open_default_keychain", error.code())),
    )?;
    let result = (|| {
        selftest_step("clean up leftovers", cleanup_selftest(&keychain))?;
        let key = selftest_step(
            "generate and persist private key",
            generate_key(&keychain, SELFTEST_TAG, SELFTEST_LABEL),
        )?;
        selftest_step(
            "deny private key export",
            if key.external_representation().is_none() {
                Ok(())
            } else {
                Err(Failure::keychain(
                    "private_key_exportable",
                    INTERNAL_COMPONENT,
                ))
            },
        )?;
        let signer = selftest_step(
            "look up private key by tag",
            KeychainSigner::recover(&keychain, SELFTEST_TAG, key.clone()),
        )
        .inspect_err(|_| {
            // Keep the original reference in case generation succeeded without saving the tag.
            let _ = selftest_step(
                "delete generated private key by reference",
                delete_selftest_item(&keychain, &key, "delete_selftest_private_key"),
            );
        })?;
        let csr = selftest_step("build CSR", signer.csr())?;
        selftest_step("verify CSR signature", signer.verify_csr(&csr))?;

        let mut params = CertificateParams::default();
        params
            .distinguished_name
            .push(DnType::CommonName, SELFTEST_LABEL);
        signer.signing_status.set(None);
        let certificate = selftest_step(
            "create self-signed certificate",
            params.self_signed(&signer).map_err(|_| {
                signer.signing_failure("sign_selftest_certificate", "build_selftest_certificate")
            }),
        )?;
        let certificate = selftest_step(
            "add certificate",
            add_certificate(&keychain, SELFTEST_LABEL, certificate.der()),
        )?;
        selftest_step(
            "find identity and sign",
            verify_identity(&keychain, &certificate, &signer.public),
        )
    })();
    let cleanup = selftest_step(
        "delete test certificate and key",
        cleanup_selftest(&keychain),
    );
    result.and(cleanup)
}

pub async fn entry() -> ExitCode {
    std::panic::set_hook(Box::new(|_| {
        eprintln!("other — The provision probe could not complete.")
    }));
    let result = if env::args_os()
        .skip(1)
        .any(|arg| arg == "--keychain-selftest")
    {
        keychain_selftest().map_err(|error| eprintln!("{}", error.message()))
    } else {
        run().await
    };
    match result {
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
            eprintln!("{}. iPhone {}", index + 1, mask(&phone.udid, 4));
        }
        select(phones.len()).map_err(report)?
    };
    let phone = phones.swap_remove(index);
    eprintln!("iPhone {}", mask(&phone.udid, 4));
    let home = env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or_else(|| report(Failure::LocalStorage))?;
    let (directory, _lock) = private_directory(&home).map_err(report)?;
    let (mut session, email) = auth::sign_in().await.map_err(|error| error.print(false))?;
    provision(phone, &mut session, &email, &directory)
        .await
        .map_err(report)
}

#[cfg(test)]
mod tests {
    const TARGET_UDID: &str = "01234567-0123456789abcdef";
    const OTHER_UDID: &str = "deadbeef-0123456789abcdef";

    fn discovery_fixture() -> Vec<UsbmuxdDevice> {
        let network = Connection::Network("192.0.2.10".parse().unwrap());
        vec![
            UsbmuxdDevice {
                device_id: 1,
                connection_type: network.clone(),
                udid: OTHER_UDID.into(),
            },
            UsbmuxdDevice {
                device_id: 2,
                connection_type: network,
                udid: TARGET_UDID.into(),
            },
            UsbmuxdDevice {
                device_id: 3,
                connection_type: Connection::Usb,
                udid: TARGET_UDID.into(),
            },
            UsbmuxdDevice {
                device_id: 4,
                connection_type: Connection::Usb,
                udid: OTHER_UDID.into(),
            },
        ]
    }

    #[tokio::test(start_paused = true)]
    async fn discovery_waits_for_the_requested_phone() {
        let address = UsbmuxdAddr::UnixSocket(UsbmuxdAddr::SOCKET_FILE.into());
        let matches = |udid: &str| same_udid(udid, TARGET_UDID);
        let mut polls = 0;
        let phones = poll_devices(
            &address,
            Some(&matches),
            Instant::now() + Duration::from_secs(5),
            async || {
                polls += 1;
                Ok(discovery_fixture()
                    .into_iter()
                    .take(if polls < 3 { 1 } else { 2 })
                    .collect())
            },
            async |_: &UsbmuxdProvider, udid: &str, connection| {
                assert_eq!(udid, TARGET_UDID);
                Ok(Some(Phone {
                    udid: udid.into(),
                    connection,
                    installed_bundles: vec![],
                }))
            },
        )
        .await
        .unwrap();
        assert_eq!(polls, 3);
        assert_eq!(phones.len(), 1);
        assert_eq!(phones[0].0.udid, TARGET_UDID);
    }

    #[tokio::test(start_paused = true)]
    async fn discovery_retries_after_a_phone_disappears_during_inspection() {
        let address = UsbmuxdAddr::UnixSocket(UsbmuxdAddr::SOCKET_FILE.into());
        let mut polls = 0;
        let mut attempted = Vec::new();
        let phones = poll_devices(
            &address,
            None,
            Instant::now() + Duration::from_secs(5),
            async || {
                polls += 1;
                if polls == 2 {
                    return Ok(vec![]);
                }
                let mut device = discovery_fixture().swap_remove(1);
                device.device_id = if polls == 1 { 2 } else { 5 };
                Ok(vec![device])
            },
            async |provider: &UsbmuxdProvider, udid: &str, connection| {
                attempted.push(provider.device_id);
                if provider.device_id == 2 {
                    return Err(IdeviceError::DeviceNotFound);
                }
                Ok(Some(Phone {
                    udid: udid.into(),
                    connection,
                    installed_bundles: vec![],
                }))
            },
        )
        .await
        .unwrap();
        assert_eq!(polls, 3);
        assert_eq!(attempted, [2, 5]);
        assert_eq!(phones[0].1.device_id, 5);
    }

    #[tokio::test(start_paused = true)]
    async fn discovery_returns_no_device_at_the_deadline_if_no_phone_appears() {
        let address = UsbmuxdAddr::UnixSocket(UsbmuxdAddr::SOCKET_FILE.into());
        let deadline = Instant::now() + Duration::from_secs(3);
        let mut polls = 0;
        let result = poll_devices(
            &address,
            None,
            deadline,
            async || {
                polls += 1;
                Ok(vec![])
            },
            async |_: &UsbmuxdProvider, _: &str, _| panic!("nothing to inspect"),
        )
        .await;
        assert!(matches!(result, Err(Failure::NoDevice)));
        assert!(Instant::now() >= deadline);
        assert_eq!(polls, 3);
    }

    #[tokio::test]
    async fn recorded_device_is_inspected_on_usb_before_any_wireless_entry() {
        let matches = |udid: &str| same_udid(udid, TARGET_UDID);
        let phones = inspect_devices(
            discovery_fixture(),
            &UsbmuxdAddr::UnixSocket(UsbmuxdAddr::SOCKET_FILE.into()),
            Some(&matches),
            Instant::now() + Duration::from_secs(1),
            &mut Vec::new(),
            async |provider: &UsbmuxdProvider, udid: &str, connection| {
                assert_eq!(provider.device_id, 3);
                Ok(Some(Phone {
                    udid: udid.into(),
                    connection,
                    installed_bundles: vec![],
                }))
            },
        )
        .await
        .unwrap();
        assert_eq!(phones.len(), 1);
        assert_eq!(phones[0].0.connection, Connection::Usb);
    }

    #[tokio::test(start_paused = true)]
    async fn failed_usb_preflight_preserves_the_error_and_allows_only_same_udid_fallback() {
        let address = UsbmuxdAddr::UnixSocket(UsbmuxdAddr::SOCKET_FILE.into());
        for same_udid_visible in [false, true] {
            let mut polls = 0;
            let mut attempted = Vec::new();
            let result = poll_devices(
                &address,
                None,
                Instant::now() + Duration::from_secs(3),
                async || {
                    polls += 1;
                    Ok(discovery_fixture()
                        .into_iter()
                        .filter(|device| match device.device_id {
                            1 => true,
                            2 => polls > 1 && same_udid_visible,
                            3 => polls == 1,
                            _ => false,
                        })
                        .collect())
                },
                async |provider: &UsbmuxdProvider, udid: &str, connection| {
                    attempted.push(provider.device_id);
                    if connection == Connection::Usb {
                        return Err(IdeviceError::DeviceLocked);
                    }
                    Ok(Some(Phone {
                        udid: udid.into(),
                        connection,
                        installed_bundles: vec![],
                    }))
                },
            )
            .await;
            if same_udid_visible {
                let phones = result.unwrap();
                assert_eq!(phones.len(), 1);
                assert_eq!(phones[0].0.udid, TARGET_UDID);
                assert_eq!(attempted, [3, 2]);
            } else {
                assert!(matches!(result, Err(Failure::DevicePreflight)));
                assert_eq!(attempted, [3]);
            }
        }
    }

    #[test]
    fn device_candidates_prefer_usb_and_keep_network_fallbacks() {
        let device = |device_id, connection_type| UsbmuxdDevice {
            device_id,
            connection_type,
            udid: "01234567-0123456789abcdef".into(),
        };
        let network = || Connection::Network("192.0.2.10".parse().unwrap());
        let only_network = preferred_devices(vec![device(1, network())]);
        assert_eq!(only_network[0].device_id, 1);
        let both = preferred_devices(vec![
            device(1, network()),
            device(2, Connection::Usb),
            device(3, Connection::Unknown("fixture".into())),
        ]);
        assert_eq!(
            both.iter()
                .map(|device| device.device_id)
                .collect::<Vec<_>>(),
            [2, 1]
        );
    }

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
        use rsa::{RsaPrivateKey, pkcs1::EncodeRsaPrivateKey};
        use security_framework_sys::key::SecKeyCreateWithData;

        // Exercise signing without creating a persistent item in the developer's keychain.
        let private = RsaPrivateKey::new(&mut rand::rngs::OsRng, 2048).unwrap();
        let pkcs1 = private.to_pkcs1_der().unwrap();
        let data = CFData::from_buffer(pkcs1.as_bytes());
        // SAFETY: these Security constants are CFStrings and the data and dictionary are live.
        let key = unsafe {
            let attributes = CFDictionary::from_CFType_pairs(&[
                (
                    CFString::wrap_under_get_rule(kSecAttrKeyType),
                    CFString::wrap_under_get_rule(kSecAttrKeyTypeRSA),
                ),
                (
                    CFString::wrap_under_get_rule(kSecAttrKeyClass),
                    CFString::wrap_under_get_rule(kSecAttrKeyClassPrivate),
                ),
            ]);
            SecKeyCreateWithData(
                data.as_concrete_TypeRef(),
                attributes.as_concrete_TypeRef(),
                std::ptr::null_mut(),
            )
        };
        assert!(!key.is_null());
        // SAFETY: SecKeyCreateWithData returned a non-null, owned SecKeyRef.
        let signer = KeychainSigner::new(unsafe { SecKey::wrap_under_create_rule(key) }).unwrap();
        signer.verify_csr(&signer.csr().unwrap()).unwrap();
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
