use std::{
    fmt, fs::OpenOptions, future::Future, io::Read, os::unix::fs::OpenOptionsExt, pin::Pin,
    time::Duration,
};

use idevice::{
    Idevice, IdeviceError, IdeviceService,
    afc::{AfcClient, errors::AfcError, file::FileDescriptor, opcode::AfcFopenMode},
    house_arrest::HouseArrestClient,
    installation_proxy::InstallationProxyClient,
    lockdown::LockdownClient,
    pairing_file::PairingFile,
    provider::{IdeviceProvider, UsbmuxdProvider},
    remote_pairing::{RemotePairingLockdownService, RpPairingFile},
    usbmuxd::Connection,
};
use plist::Value;
use zeroize::Zeroizing;

use super::{Result, usb_address};
use crate::provision::{BUNDLE_PREFIX, consent, mask, same_udid, select, valid_udid};

const MAX_BYTES: usize = 1024 * 1024;
const DIRECTORY: &str = "/Documents/ParrotInstaller";
const INCOMING: &str = "/Documents/ParrotInstaller/pairing.incoming";
const STAGED: &str = "/Documents/ParrotInstaller/pairing.staged";
const RECORD_ERROR: &str = "Could not prepare a complete pairing record for this iPhone.";
const STAGING_ERROR: &str = "Could not stage the pairing file on this iPhone.";

pub(super) struct PairedUsb<'a> {
    usb: &'a UsbmuxdProvider,
    record: PairingFile,
}

impl fmt::Debug for PairedUsb<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("PairedUsb")
    }
}

impl IdeviceProvider for PairedUsb<'_> {
    fn connect(
        &self,
        port: u16,
    ) -> Pin<Box<dyn Future<Output = std::result::Result<Idevice, IdeviceError>> + Send>> {
        self.usb.connect(port)
    }

    fn label(&self) -> &str {
        self.usb.label()
    }

    fn get_pairing_file(
        &self,
    ) -> Pin<Box<dyn Future<Output = std::result::Result<PairingFile, IdeviceError>> + Send>> {
        let record = self.record.clone();
        Box::pin(async move { Ok(record) })
    }
}

fn disk_record(udid: &str) -> Option<PairingFile> {
    if !valid_udid(udid) {
        return None;
    }
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW_ANY | libc::O_NONBLOCK)
        .open(format!("/private/var/db/lockdown/{udid}.plist"))
        .ok()?;
    if !file.metadata().ok()?.is_file() {
        return None;
    }
    let mut bytes = Zeroizing::new(Vec::new());
    file.take((MAX_BYTES + 1) as u64)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() > MAX_BYTES {
        return None;
    }
    PairingFile::from_bytes(&bytes).ok()
}

fn validate_record(bytes: &[u8], udid: &str) -> Result<()> {
    if bytes.len() > MAX_BYTES || !valid_udid(udid) {
        return Err(RECORD_ERROR.into());
    }
    let Value::Dictionary(fields) =
        Value::from_reader(std::io::Cursor::new(bytes)).map_err(|_| RECORD_ERROR)?
    else {
        return Err(RECORD_ERROR.into());
    };
    let string = |key| {
        fields
            .get(key)
            .and_then(Value::as_string)
            .filter(|s| !s.trim().is_empty() && !s.chars().any(char::is_control))
    };
    if !string("UDID").is_some_and(|id| valid_udid(id) && same_udid(id, udid)) {
        return Err(RECORD_ERROR.into());
    }
    let data = |key| fields.get(key).and_then(Value::as_data);
    let valid = string("identifier").is_some()
        && ["public_key", "private_key"]
            .into_iter()
            .all(|key| data(key).is_some_and(|d| d.len() == 32))
        && (!fields.contains_key("alt_irk") || data("alt_irk").is_some_and(|d| d.len() == 16));
    if !valid {
        return Err(RECORD_ERROR.into());
    }
    Ok(())
}

const ACCESS_ERROR: &str =
    "Could not communicate with the USB device. Reconnect and unlock your iPhone, then try again.";
const LOCKED_ERROR: &str = "The iPhone is locked. Unlock it and try again.";
const REMOTE_ERROR: &str = "Could not prepare a remote pairing record over USB. You can import a remote pairing file manually in Parrot on your iPhone.";

fn device_error(error: IdeviceError, fallback: &str) -> String {
    match error {
        IdeviceError::DeviceLocked => LOCKED_ERROR.to_owned(),
        IdeviceError::Socket(_)
        | IdeviceError::NoEstablishedConnection
        | IdeviceError::DeviceNotFound
        | IdeviceError::Timeout => ACCESS_ERROR.to_owned(),
        _ => fallback.to_owned(),
    }
}

pub(super) async fn paired_usb(usb: &UsbmuxdProvider) -> Result<PairedUsb<'_>> {
    let trust_error = "Could not read a trusted USB pairing record. Open the iPhone in Finder, unlock it, approve Trust on the Mac and iPhone, then retry.";
    let mut lockdown = LockdownClient::connect(usb)
        .await
        .map_err(|error| device_error(error, ACCESS_ERROR))?;
    let record = match usb.get_pairing_file().await {
        Ok(record) => record,
        Err(error) => disk_record(&usb.udid).ok_or_else(|| device_error(error, trust_error))?,
    };
    lockdown
        .start_session(&record)
        .await
        .map_err(|error| device_error(error,
            "The iPhone denied the USB session. Unlock it and confirm that it trusts this Mac in Finder, then retry."))?;
    Ok(PairedUsb { usb, record })
}

trait StageFile {
    async fn write(&mut self, bytes: &[u8]) -> std::result::Result<(), IdeviceError>;
    async fn close(self) -> std::result::Result<(), IdeviceError>;
}

impl StageFile for FileDescriptor<'_> {
    async fn write(&mut self, bytes: &[u8]) -> std::result::Result<(), IdeviceError> {
        self.write_entire(bytes).await
    }

    async fn close(self) -> std::result::Result<(), IdeviceError> {
        FileDescriptor::close(self).await
    }
}

trait StageAfc {
    async fn mkdir(&mut self, path: &str) -> std::result::Result<(), IdeviceError>;
    async fn exists(&mut self, path: &str) -> std::result::Result<bool, IdeviceError>;
    async fn unlink(&mut self, path: &str) -> std::result::Result<(), IdeviceError>;
    async fn create(
        &mut self,
        path: &str,
    ) -> std::result::Result<impl StageFile + '_, IdeviceError>;
    async fn publish(&mut self, from: &str, to: &str) -> std::result::Result<(), IdeviceError>;
}

impl StageAfc for AfcClient {
    async fn mkdir(&mut self, path: &str) -> std::result::Result<(), IdeviceError> {
        self.mk_dir(path).await
    }

    async fn exists(&mut self, path: &str) -> std::result::Result<bool, IdeviceError> {
        match self.get_file_info_raw(path).await {
            Ok(_) => Ok(true),
            Err(IdeviceError::Afc(AfcError::ObjectNotFound)) => Ok(false),
            Err(error) => Err(error),
        }
    }

    async fn unlink(&mut self, path: &str) -> std::result::Result<(), IdeviceError> {
        match self.remove(path).await {
            Err(IdeviceError::Afc(AfcError::ObjectNotFound)) => Ok(()),
            result => result,
        }
    }

    async fn create(
        &mut self,
        path: &str,
    ) -> std::result::Result<impl StageFile + '_, IdeviceError> {
        self.open(path, AfcFopenMode::WrOnly).await
    }

    async fn publish(&mut self, from: &str, to: &str) -> std::result::Result<(), IdeviceError> {
        self.rename(from, to).await
    }
}

#[derive(Debug, PartialEq, Eq)]
enum Staged {
    Published,
    Pending,
}

async fn stage(
    afc: &mut impl StageAfc,
    wifi: &impl WifiDebugging,
    record: impl Future<Output = Result<Zeroizing<Vec<u8>>>>,
) -> Result<Staged> {
    let failed = |error| device_error(error, STAGING_ERROR);
    match afc.mkdir(DIRECTORY).await {
        Ok(()) | Err(IdeviceError::Afc(AfcError::ObjectExists)) => {}
        Err(error) => return Err(failed(error)),
    }
    afc.unlink(INCOMING).await.map_err(failed)?;
    if afc.exists(STAGED).await.map_err(failed)? {
        return Ok(Staged::Pending);
    }
    let enable_debugging = !wifi.enabled(WIFI_DEBUGGING).await?;
    let enable_connections = !wifi.enabled(WIFI_CONNECTIONS).await?;
    let mut changed = Vec::new();
    let change = async {
        for (key, enable) in [
            (WIFI_DEBUGGING, enable_debugging),
            (WIFI_CONNECTIONS, enable_connections),
        ] {
            if enable {
                // A failed set can still have reached the phone before losing its reply.
                changed.push(key);
                wifi.set_enabled(key, true).await?;
            }
        }
        let bytes = record.await?;
        super::machine::check_cancellation().map_err(str::to_owned)?;
        publish_record(afc, bytes).await
    };
    let result = tokio::select! {
        result = tokio::time::timeout(std::time::Duration::from_secs(30), change) => result.ok(),
        () = super::machine::wait_for_cancellation() => None,
    };
    if result.is_none() {
        let _ = tokio::time::timeout(std::time::Duration::from_secs(2), afc.unlink(INCOMING)).await;
    }
    if let Err(error) = result.unwrap_or_else(|| Err(STAGING_ERROR.into())) {
        let mut restored = true;
        for key in changed.into_iter().rev() {
            restored &= matches!(
                tokio::time::timeout(Duration::from_secs(2), wifi.set_enabled(key, false)).await,
                Ok(Ok(()))
            );
        }
        if !restored {
            return Err(format!(
                "{error} Could not restore Wi-Fi settings. Reconnect and unlock the iPhone to check its settings."
            ));
        }
        return Err(error);
    }
    Ok(Staged::Published)
}

async fn publish_record(afc: &mut impl StageAfc, bytes: Zeroizing<Vec<u8>>) -> Result<()> {
    if bytes.is_empty() || bytes.len() > MAX_BYTES {
        return Err(RECORD_ERROR.into());
    }
    let result = async {
        let mut file = afc.create(INCOMING).await?;
        let written = file.write(&bytes).await;
        let closed = file.close().await;
        written.and(closed)?;
        afc.publish(INCOMING, STAGED).await
    }
    .await;
    if result.is_err() {
        let _ = afc.unlink(INCOMING).await;
    }
    result.map_err(|error| device_error(error, STAGING_ERROR))
}

async fn remote_record(usb: &PairedUsb<'_>) -> Result<Zeroizing<Vec<u8>>> {
    let name = format!("Parrot-{:016x}", rand::random::<u64>());
    let mut client = RemotePairingLockdownService::connect(usb)
        .await
        .map_err(|error| device_error(error, REMOTE_ERROR))?
        .into_client(&name)
        .map_err(|_| REMOTE_ERROR)?;
    let mut record = RpPairingFile::generate(&name);
    // The USB remote-pairing service uses this PIN over the trusted Lockdown connection.
    client
        .connect(&mut record, async || "000000".to_owned())
        .await
        .map_err(|error| device_error(error, REMOTE_ERROR))?;
    let bytes = Zeroizing::new(record.to_bytes());
    let mut fields: plist::Dictionary = plist::from_bytes(&bytes).map_err(|_| REMOTE_ERROR)?;
    fields.insert("UDID".into(), usb.usb.udid.clone().into());
    let mut bytes = Zeroizing::new(Vec::new());
    plist::to_writer_xml(&mut *bytes, &fields).map_err(|_| REMOTE_ERROR)?;
    validate_record(&bytes, &usb.usb.udid).map_err(|_| REMOTE_ERROR)?;
    Ok(bytes)
}

const WIFI_DEBUGGING: &str = "EnableWifiDebugging";
const WIFI_CONNECTIONS: &str = "EnableWifiConnections";
const WIFI_DOMAIN: &str = "com.apple.mobile.wireless_lockdown";
const WIFI_ERROR: &str =
    "Could not read or change Wi-Fi debugging. Unlock your iPhone and try again.";

trait WifiDebugging {
    async fn enabled(&self, key: &'static str) -> Result<bool>;
    async fn set_enabled(&self, key: &'static str, enabled: bool) -> Result<()>;
}

impl PairedUsb<'_> {
    async fn wifi_session(&self) -> Result<LockdownClient> {
        let mut lockdown = LockdownClient::connect(self)
            .await
            .map_err(|error| device_error(error, WIFI_ERROR))?;
        lockdown
            .start_session(&self.record)
            .await
            .map_err(|error| device_error(error, WIFI_ERROR))?;
        Ok(lockdown)
    }
}

impl WifiDebugging for PairedUsb<'_> {
    async fn enabled(&self, key: &'static str) -> Result<bool> {
        let mut lockdown = self.wifi_session().await?;
        let settings = lockdown
            .get_value(None, Some(WIFI_DOMAIN))
            .await
            .map_err(|error| device_error(error, WIFI_ERROR))?;
        match settings.as_dictionary().ok_or(WIFI_ERROR)?.get(key) {
            Some(value) => value.as_boolean().ok_or_else(|| WIFI_ERROR.to_owned()),
            None if key == WIFI_CONNECTIONS => Ok(false),
            None => Err(WIFI_ERROR.into()),
        }
    }

    async fn set_enabled(&self, key: &'static str, enabled: bool) -> Result<()> {
        self.wifi_session()
            .await?
            .set_value(key, enabled.into(), Some(WIFI_DOMAIN))
            .await
            .map_err(|error| device_error(error, WIFI_ERROR))
    }
}

pub(super) async fn transfer(usb: &PairedUsb<'_>, bundle: &str, interactive: bool) -> Result<()> {
    let house = HouseArrestClient::connect(usb)
        .await
        .map_err(|error| device_error(error,
            "Could not start the iPhone’s app-container service. Reconnect and unlock your iPhone, then retry."))?;
    let mut afc = house
        .vend_container(bundle)
        .await
        .map_err(|error| device_error(error,
            "The iPhone denied access to Parrot’s app container. Unlock the iPhone and retry, or import a remote pairing file manually in Parrot."))?;
    match stage(&mut afc, usb, async {
        tokio::time::timeout(Duration::from_secs(30), remote_record(usb))
            .await
            .map_err(|_| REMOTE_ERROR.to_owned())?
    })
    .await?
    {
        Staged::Published if interactive => {
            println!("Pairing file transferred. Open Parrot on your iPhone to finish pairing.")
        }
        Staged::Pending if interactive => println!(
            "A pairing file is already waiting. Open Parrot on your iPhone to finish pairing."
        ),
        _ => {}
    }
    Ok(())
}

fn confirm_transfer() -> Result<()> {
    consent("Create and transfer a remote pairing record to Parrot over USB and enable Wi-Fi connections and debugging on this iPhone?")
        .map_err(|error| error.message().into_owned())
}

pub(super) async fn after_install(usb: &UsbmuxdProvider, bundle: &str) -> Result<()> {
    confirm_transfer()?;
    transfer(&paired_usb(usb).await?, bundle, true).await
}

pub(super) async fn standalone() -> Result<()> {
    let address = usb_address();
    let inaccessible_usb = |error| device_error(error, ACCESS_ERROR);
    let mut mux = address.connect(1).await.map_err(inaccessible_usb)?;
    let mut phones = Vec::new();
    let mut inaccessible = false;
    let mut locked = false;
    for device in mux.get_devices().await.map_err(inaccessible_usb)? {
        if device.connection_type != Connection::Usb || !valid_udid(&device.udid) {
            continue;
        }
        let usb = device.to_provider(address.clone(), "Parrot Installer");
        let product = tokio::time::timeout(Duration::from_secs(10), async {
            LockdownClient::connect(&usb)
                .await?
                .get_value(Some("ProductType"), None)
                .await
        })
        .await;
        match product {
            Ok(Ok(Value::String(product))) if product.starts_with("iPhone") => phones.push(usb),
            Ok(Ok(Value::String(_))) => {}
            Ok(Err(IdeviceError::DeviceLocked)) => locked = true,
            _ => inaccessible = true,
        }
    }
    let usb = match phones.as_slice() {
        [] if locked => return Err(LOCKED_ERROR.into()),
        [] if inaccessible => return Err(ACCESS_ERROR.into()),
        [] => return Err("Connect your iPhone over USB and try again.".into()),
        [usb] => usb,
        phones => {
            for (index, usb) in phones.iter().enumerate() {
                eprintln!("{}. USB iPhone {}", index + 1, mask(&usb.udid, 4));
            }
            &phones[select(phones.len()).map_err(|error| error.message().into_owned())?]
        }
    };
    eprintln!("USB iPhone {}", mask(&usb.udid, 4));
    confirm_transfer()?;
    let paired = paired_usb(usb).await?;
    let lookup_error =
        "Could not look up the installed Parrot app. Unlock your iPhone and try again.";
    let mut proxy = InstallationProxyClient::connect(&paired)
        .await
        .map_err(|error| device_error(error, lookup_error))?;
    let mut bundles: Vec<_> = proxy
        .get_apps(Some("User"), None)
        .await
        .map_err(|error| device_error(error, lookup_error))?
        .into_keys()
        .filter(|bundle| {
            bundle.strip_prefix(BUNDLE_PREFIX).is_some_and(|team| {
                team.len() >= 5 && team.bytes().all(|b| b.is_ascii_alphanumeric())
            })
        })
        .collect();
    bundles.sort_unstable();
    let bundle = match bundles.as_slice() {
        [] => return Err("Install a developer-signed copy of Parrot on this iPhone first.".into()),
        [bundle] => bundle,
        bundles => {
            for (index, bundle) in bundles.iter().enumerate() {
                eprintln!(
                    "{}. Parrot (team {})",
                    index + 1,
                    mask(&bundle[BUNDLE_PREFIX.len()..], 2)
                );
            }
            &bundles[select(bundles.len()).map_err(|error| error.message().into_owned())?]
        }
    };
    transfer(&paired, bundle, true).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use plist::Dictionary;

    const UDID: &str = "01234567-0123456789abcdef";

    fn record() -> Dictionary {
        let mut fields = Dictionary::new();
        fields.insert("UDID".into(), UDID.into());
        fields.insert("identifier".into(), "fixture-identifier".into());
        fields.insert("public_key".into(), Value::Data(vec![1; 32]));
        fields.insert("private_key".into(), Value::Data(vec![2; 32]));
        fields
    }

    fn serialize(fields: Dictionary) -> Vec<u8> {
        let mut bytes = Vec::new();
        plist::to_writer_binary(&mut bytes, &fields).unwrap();
        bytes
    }

    #[test]
    fn validates_complete_record_for_selected_device() {
        assert!(validate_record(&serialize(record()), UDID).is_ok());
        let mut fields = record();
        fields.insert("UDID".into(), "11234567-0123456789abcdef".into());
        assert!(validate_record(&serialize(fields), UDID).is_err());
    }

    #[test]
    fn rejects_missing_empty_or_wrongly_typed_fields_and_oversize() {
        for (key, value) in record() {
            let mut fields = record();
            fields.remove(&key);
            assert!(
                validate_record(&serialize(fields.clone()), UDID).is_err(),
                "{key}"
            );
            fields.insert(
                key.clone(),
                match value {
                    Value::String(_) => "".into(),
                    _ => Value::Data(vec![]),
                },
            );
            assert!(
                validate_record(&serialize(fields.clone()), UDID).is_err(),
                "{key}"
            );
            fields.insert(key.clone(), Value::Boolean(true));
            assert!(validate_record(&serialize(fields), UDID).is_err(), "{key}");
        }
        assert!(validate_record(&vec![0; MAX_BYTES + 1], UDID).is_err());
    }

    #[test]
    fn validates_remote_record_key_lengths_and_device_id() {
        let mut fields = Dictionary::new();
        fields.insert("UDID".into(), UDID.into());
        fields.insert("identifier".into(), "fixture-identifier".into());
        fields.insert("public_key".into(), Value::Data(vec![1; 32]));
        fields.insert("private_key".into(), Value::Data(vec![2; 32]));
        assert!(validate_record(&serialize(fields.clone()), UDID).is_ok());
        fields.insert("alt_irk".into(), Value::Data(vec![3; 15]));
        assert!(validate_record(&serialize(fields.clone()), UDID).is_err());
        fields.insert("alt_irk".into(), Value::Data(vec![3; 16]));
        fields.insert("private_key".into(), Value::Data(vec![2; 31]));
        assert!(validate_record(&serialize(fields.clone()), UDID).is_err());
        fields.insert("private_key".into(), Value::Data(vec![2; 32]));
        fields.remove("UDID");
        assert!(validate_record(&serialize(fields), UDID).is_err());
    }

    #[test]
    fn distinguishes_locked_and_disconnected_devices_without_displaying_payloads() {
        assert_eq!(
            device_error(IdeviceError::DeviceLocked, REMOTE_ERROR),
            LOCKED_ERROR
        );
        assert_eq!(
            device_error(IdeviceError::DeviceNotFound, REMOTE_ERROR),
            ACCESS_ERROR
        );
        assert_eq!(
            device_error(
                IdeviceError::UnexpectedResponse("private response".into()),
                REMOTE_ERROR
            ),
            REMOTE_ERROR,
        );
    }

    #[test]
    fn rejects_missing_or_invalid_pair_setup_ciphertext() {
        use idevice::remote_pairing::{decrypt_pair_setup_response, errors::RemotePairingError};

        for ciphertext in [&[][..], &[0; 32][..]] {
            assert!(matches!(
                decrypt_pair_setup_response((&[0; 32]).into(), ciphertext),
                Err(IdeviceError::RemotePairing(
                    RemotePairingError::ChachaEncryption(_)
                ))
            ));
        }
    }

    #[test]
    fn rejects_lockdown_records() {
        let mut fields = Dictionary::new();
        fields.insert("UDID".into(), UDID.into());
        for key in ["HostID", "SystemBUID", "WiFiMACAddress"] {
            fields.insert(key.into(), "fixture".into());
        }
        for key in [
            "DeviceCertificate",
            "HostCertificate",
            "HostPrivateKey",
            "RootCertificate",
            "RootPrivateKey",
            "EscrowBag",
        ] {
            fields.insert(key.into(), Value::Data(vec![1]));
        }
        assert!(validate_record(&serialize(fields), UDID).is_err());
    }

    struct MockWifi {
        enabled: bool,
        writes: std::cell::RefCell<Vec<(&'static str, bool)>>,
    }

    impl MockWifi {
        fn new(enabled: bool) -> Self {
            Self {
                enabled,
                writes: Default::default(),
            }
        }
    }

    impl WifiDebugging for MockWifi {
        async fn enabled(&self, _key: &'static str) -> Result<bool> {
            Ok(self.enabled)
        }

        async fn set_enabled(&self, key: &'static str, enabled: bool) -> Result<()> {
            self.writes.borrow_mut().push((key, enabled));
            Ok(())
        }
    }

    #[tokio::test]
    async fn restores_wifi_after_remote_pairing_failure_only_if_changed() {
        for enabled in [false, true] {
            let mut afc = MockAfc::default();
            let wifi = MockWifi::new(enabled);
            assert_eq!(
                stage(&mut afc, &wifi, async { Err(REMOTE_ERROR.into()) }).await,
                Err(REMOTE_ERROR.into()),
            );
            assert_eq!(afc.calls, ["mkdir", "unlink", "exists"]);
            let expected: &[(&str, bool)] = if enabled {
                &[]
            } else {
                &[
                    (WIFI_DEBUGGING, true),
                    (WIFI_CONNECTIONS, true),
                    (WIFI_CONNECTIONS, false),
                    (WIFI_DEBUGGING, false),
                ]
            };
            assert_eq!(*wifi.writes.borrow(), expected);
        }
    }

    #[derive(Default)]
    struct MockAfc {
        calls: Vec<&'static str>,
        pending: bool,
        fail: Option<&'static str>,
    }

    type DeviceResult<T> = std::result::Result<T, IdeviceError>;

    impl MockAfc {
        fn call(&mut self, action: &'static str) -> DeviceResult<()> {
            self.calls.push(action);
            if self.fail == Some(action) {
                Err(AfcError::ObjectNotFound.into())
            } else {
                Ok(())
            }
        }
    }

    struct MockFile<'a>(&'a mut MockAfc);

    impl StageFile for MockFile<'_> {
        async fn write(&mut self, bytes: &[u8]) -> DeviceResult<()> {
            assert_eq!(bytes, b"record");
            self.0.call("write")
        }

        async fn close(self) -> DeviceResult<()> {
            self.0.call("close")
        }
    }

    impl StageAfc for MockAfc {
        async fn mkdir(&mut self, path: &str) -> DeviceResult<()> {
            assert_eq!(path, DIRECTORY);
            self.call("mkdir")
        }

        async fn exists(&mut self, path: &str) -> DeviceResult<bool> {
            assert_eq!(path, STAGED);
            self.call("exists")?;
            Ok(self.pending)
        }

        async fn unlink(&mut self, path: &str) -> DeviceResult<()> {
            assert_eq!(path, INCOMING);
            self.call("unlink")
        }

        async fn create(&mut self, path: &str) -> DeviceResult<impl StageFile + '_> {
            assert_eq!(path, INCOMING);
            self.call("create")?;
            Ok(MockFile(self))
        }

        async fn publish(&mut self, from: &str, to: &str) -> DeviceResult<()> {
            assert_eq!((from, to), (INCOMING, STAGED));
            self.call("rename")
        }
    }

    #[tokio::test]
    async fn closes_before_publishing() {
        let mut afc = MockAfc::default();
        let wifi = MockWifi::new(false);
        assert_eq!(
            stage(&mut afc, &wifi, async {
                Ok(Zeroizing::new(b"record".to_vec()))
            })
            .await
            .unwrap(),
            Staged::Published
        );
        assert_eq!(
            *wifi.writes.borrow(),
            [(WIFI_DEBUGGING, true), (WIFI_CONNECTIONS, true)]
        );
        assert_eq!(
            afc.calls,
            [
                "mkdir", "unlink", "exists", "create", "write", "close", "rename"
            ]
        );
    }

    #[tokio::test]
    async fn leaves_pending_file_and_cleans_abandoned_incoming() {
        let mut afc = MockAfc {
            pending: true,
            ..Default::default()
        };
        let wifi = MockWifi::new(false);
        assert_eq!(
            stage(&mut afc, &wifi, async {
                panic!("a pending transfer must not generate another record")
            })
            .await
            .unwrap(),
            Staged::Pending
        );
        assert!(wifi.writes.borrow().is_empty());
        assert_eq!(afc.calls, ["mkdir", "unlink", "exists"]);
    }

    #[tokio::test]
    async fn cleans_up_after_write_close_or_rename_failure() {
        for fail in ["write", "close", "rename"] {
            let mut afc = MockAfc {
                fail: Some(fail),
                ..Default::default()
            };
            let wifi = MockWifi::new(false);
            assert!(
                stage(&mut afc, &wifi, async {
                    Ok(Zeroizing::new(b"record".to_vec()))
                })
                .await
                .is_err()
            );
            assert_eq!(
                *wifi.writes.borrow(),
                [
                    (WIFI_DEBUGGING, true),
                    (WIFI_CONNECTIONS, true),
                    (WIFI_CONNECTIONS, false),
                    (WIFI_DEBUGGING, false),
                ]
            );
            let mut expected = vec!["mkdir", "unlink", "exists", "create", "write", "close"];
            if fail == "rename" {
                expected.push("rename");
            }
            expected.push("unlink");
            assert_eq!(afc.calls, expected);
        }
    }

    #[tokio::test]
    async fn rejects_oversize_before_opening_file() {
        let mut afc = MockAfc::default();
        let wifi = MockWifi::new(false);
        assert!(
            stage(&mut afc, &wifi, async {
                Ok(Zeroizing::new(vec![0; MAX_BYTES + 1]))
            })
            .await
            .is_err()
        );
        assert_eq!(afc.calls, ["mkdir", "unlink", "exists"]);
    }
}
