use std::net::{IpAddr, SocketAddr};

use idevice::{
    Idevice, IdeviceError, IdeviceService,
    heartbeat::HeartbeatClient,
    lockdown::LockdownClient,
    provider::{RsdProvider, TcpProvider},
    usbmuxd::Connection,
};

use super::{Duration, Phone, usb_address};
use crate::provision::{inspect_phone, installer_label, valid_udid};

pub(super) struct DirectConnection {
    pub(super) provider: TcpProvider,
    _heartbeat: Heartbeat,
}

struct Heartbeat(tokio::task::JoinHandle<()>);

impl Drop for Heartbeat {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(super) fn valid_address(address: &str) -> bool {
    if address.parse::<IpAddr>().is_ok() {
        return true;
    }
    let hostname = address.strip_suffix('.').unwrap_or(address);
    hostname.len() <= 253
        && hostname.bytes().any(|b| b.is_ascii_alphabetic())
        && hostname.split('.').all(|label| {
            (1..=63).contains(&label.len())
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

async fn connect(
    endpoint: SocketAddr,
    known_udid: Option<&str>,
) -> Result<(Phone, DirectConnection), &'static str> {
    let mut ip = endpoint.ip();
    let label = installer_label(&Connection::Network(ip));
    let mut mux = usb_address()
        .connect(1)
        .await
        .map_err(|_| "pair_record_missing")?;
    let visible = if known_udid.is_none() {
        mux.get_devices()
            .await
            .unwrap_or_default()
            .into_iter()
            .find(|device| {
                device.connection_type == Connection::Network(ip) && valid_udid(&device.udid)
            })
            .map(|device| device.udid)
    } else {
        None
    };
    let udid = match known_udid.or(visible.as_deref()) {
        Some(udid) => udid.to_owned(),
        None => {
            // Read only the device ID before trust is established. The authenticated
            // session checks it again against the record returned by usbmuxd.
            let socket = ip
                .connect_to_service_port(endpoint.port())
                .await
                .map_err(|_| "address_unreachable")?;
            let mut lockdown = LockdownClient::new(Idevice::new(socket, label));
            let value = lockdown
                .get_value(Some("UniqueDeviceID"), None)
                .await
                .map_err(|error| {
                    if matches!(error, IdeviceError::DeviceLocked) {
                        "device_locked"
                    } else {
                        "device_identity_unavailable"
                    }
                })?;
            value
                .as_string()
                .filter(|id| valid_udid(id))
                .ok_or("device_identity_unavailable")?
                .to_owned()
        }
    };
    let pairing_file = mux
        .get_pair_record(&udid)
        .await
        .map_err(|_| "pair_record_missing")?;
    let provider = TcpProvider {
        addr: ip,
        scope_id: match endpoint {
            SocketAddr::V4(_) => None,
            SocketAddr::V6(endpoint) => Some(endpoint.scope_id()),
        },
        pairing_file,
        // The pinned build uses this label to require pairing-certificate verification.
        label: label.into(),
    };
    let map_error = |error| match error {
        IdeviceError::DeviceLocked => "device_locked",
        IdeviceError::InvalidHostID => "pair_record_missing",
        _ => "address_unreachable",
    };
    // Without usbmuxd, the installer owns the heartbeat for the life of the job.
    let mut client = HeartbeatClient::connect(&provider)
        .await
        .map_err(map_error)?;
    let heartbeat = Heartbeat(tokio::spawn(async move {
        let mut timeout = 30;
        while let Ok(interval) = client.get_marco(timeout).await {
            if client.send_polo().await.is_err() {
                break;
            }
            timeout = interval.clamp(1, 120) + 5;
        }
    }));
    let phone = inspect_phone(&provider, &udid, Connection::Network(ip))
        .await
        .map_err(map_error)?
        .ok_or("address_unreachable")?;
    Ok((
        phone,
        DirectConnection {
            provider,
            _heartbeat: heartbeat,
        },
    ))
}

pub(super) async fn discover(
    address: &str,
    known_udid: Option<&str>,
) -> Result<(Phone, DirectConnection), &'static str> {
    if !valid_address(address) {
        return Err("invalid_address");
    }
    tokio::time::timeout(Duration::from_secs(20), async {
        let endpoints = tokio::net::lookup_host((address, LockdownClient::LOCKDOWND_PORT))
            .await
            .map_err(|_| "address_unreachable")?;
        let mut failure = "address_unreachable";
        for endpoint in endpoints {
            match tokio::time::timeout(Duration::from_secs(8), connect(endpoint, known_udid)).await
            {
                Ok(Ok(device)) => return Ok(device),
                Ok(Err(error)) if error != "address_unreachable" => failure = error,
                _ => {}
            }
        }
        Err(failure)
    })
    .await
    .map_err(|_| "address_unreachable")?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_only_ip_literals_and_dns_hostnames() {
        for valid in [
            "100.64.0.10",
            "2001:db8::1",
            "::1",
            "phone",
            "phone.example.",
            "phone-1.example",
        ] {
            assert!(valid_address(valid), "{valid}");
        }
        for invalid in [
            "",
            " phone",
            "phone\n",
            "https://phone",
            "phone:62078",
            "100.64.0.10:62078",
            "[2001:db8::1]",
            "fe80::1%en0",
            "phone/path",
            "user@phone",
            "-phone",
            "phone-",
            "phone..local",
            "_phone.local",
            "999.1.2.3",
            "☎.local",
        ] {
            assert!(!valid_address(invalid), "{invalid}");
        }
        assert!(!valid_address(&"a".repeat(64)));
    }
}
