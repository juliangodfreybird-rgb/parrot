use std::{
    ffi::CString,
    io::ErrorKind,
    net::{IpAddr, Ipv6Addr, SocketAddr, SocketAddrV6},
};

use tokio::{
    net::TcpStream,
    time::{Instant, timeout_at},
};

use idevice::{
    Idevice, IdeviceError, IdeviceService, heartbeat::HeartbeatClient, lockdown::LockdownClient,
    provider::TcpProvider, usbmuxd::Connection,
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
    if let Some((ip, zone)) = address.split_once('%') {
        return ip.parse::<Ipv6Addr>().is_ok()
            && !zone.is_empty()
            && zone
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
            && (!zone.bytes().all(|b| b.is_ascii_digit()) || zone.parse::<u32>().is_ok());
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

fn scoped_endpoint(address: &str, port: u16) -> Option<SocketAddr> {
    let (ip, zone) = address.split_once('%')?;
    let scope = match zone.parse::<u32>() {
        Ok(scope) => scope,
        Err(_) => {
            let zone = CString::new(zone).ok()?;
            // SAFETY: zone is a live, NUL-terminated interface name.
            let scope = unsafe { libc::if_nametoindex(zone.as_ptr()) };
            if scope == 0 {
                return None;
            }
            scope
        }
    };
    Some(SocketAddrV6::new(ip.parse().ok()?, port, 0, scope).into())
}

fn device_error(error: IdeviceError, fallback: &'static str) -> &'static str {
    match error {
        IdeviceError::Socket(error)
            if matches!(
                error.kind(),
                ErrorKind::ConnectionReset | ErrorKind::BrokenPipe
            ) =>
        {
            "address_reset"
        }
        IdeviceError::DeviceLocked => "device_locked",
        IdeviceError::InvalidHostID => "pair_record_missing",
        _ => fallback,
    }
}

async fn connect(
    endpoint: SocketAddr,
    known_udid: Option<&str>,
) -> Result<(Phone, DirectConnection), &'static str> {
    let ip = endpoint.ip();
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
            let socket = TcpStream::connect(endpoint)
                .await
                .map_err(|_| "address_unreachable")?;
            let mut lockdown = LockdownClient::new(Idevice::new(Box::new(socket), label));
            let value = lockdown
                .get_value(Some("UniqueDeviceID"), None)
                .await
                .map_err(|error| device_error(error, "device_identity_unavailable"))?;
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
    let map_error = |error| device_error(error, "address_unreachable");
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
    let deadline = Instant::now() + Duration::from_secs(20);
    let port = LockdownClient::LOCKDOWND_PORT;
    let endpoints: Vec<_> = if address.contains('%') {
        vec![scoped_endpoint(address, port).ok_or("address_unreachable")?]
    } else {
        timeout_at(deadline, tokio::net::lookup_host((address, port)))
            .await
            .map_err(|_| "address_unreachable")?
            .map_err(|_| "address_unreachable")?
            .collect()
    };
    let mut failure = "address_unreachable";
    for endpoint in endpoints {
        if Instant::now() >= deadline {
            break;
        }
        match timeout_at(
            deadline.min(Instant::now() + Duration::from_secs(8)),
            connect(endpoint, known_udid),
        )
        .await
        {
            Ok(Ok(device)) => return Ok(device),
            Ok(Err("address_reset")) => failure = "address_reset",
            Ok(Err(error)) if error != "address_unreachable" && failure != "address_reset" => {
                failure = error
            }
            _ => {}
        }
    }
    Err(failure)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scoped_address_preserves_scope_and_port() {
        assert_eq!(
            scoped_endpoint("fe80::1%12", 62078),
            Some("[fe80::1%12]:62078".parse().unwrap())
        );
        let Some(SocketAddr::V6(loopback)) = scoped_endpoint("fe80::1%lo0", 62078) else {
            panic!("expected the macOS loopback interface");
        };
        assert_ne!(loopback.scope_id(), 0);
    }

    #[test]
    fn lockdown_reset_on_read_or_write_has_its_own_error() {
        for fallback in ["device_identity_unavailable", "address_unreachable"] {
            for kind in [ErrorKind::ConnectionReset, ErrorKind::BrokenPipe] {
                assert_eq!(
                    device_error(std::io::Error::from(kind).into(), fallback),
                    "address_reset"
                );
            }
            for kind in [ErrorKind::ConnectionRefused, ErrorKind::UnexpectedEof] {
                assert_eq!(
                    device_error(std::io::Error::from(kind).into(), fallback),
                    fallback
                );
            }
        }
    }

    #[test]
    fn accepts_only_ip_literals_and_dns_hostnames() {
        for valid in [
            "100.64.0.10",
            "2001:db8::1",
            "::1",
            "fe80::1%en0",
            "fe80::1%12",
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
            "fe80::1%",
            "fe80::1%en0%1",
            "fe80::1%4294967296",
            "192.0.2.1%en0",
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
