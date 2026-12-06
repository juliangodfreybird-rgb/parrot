"""Parrot's USB device and location session, served as newline-delimited JSON."""

import asyncio
from collections import deque
from contextlib import AsyncExitStack, asynccontextmanager, redirect_stdout, suppress
import ctypes
from dataclasses import dataclass
import hashlib
import ipaddress
import json
import logging
import os
from pathlib import Path
import plistlib
import sys
from threading import Thread
import time
from types import SimpleNamespace
from unittest.mock import patch
from weakref import WeakValueDictionary

from developer_disk_image import repo as ddi_repository
from packaging.version import Version
import requests
from urllib3.exceptions import ReadTimeoutError

from pymobiledevice3 import exceptions as exc
from pymobiledevice3.common import get_home_folder
from pymobiledevice3.dtx.exceptions import DTXNsError, DTXProtocolError
from pymobiledevice3.dtx.message import DTXMessage
from pymobiledevice3.dtx.structs import DTXMessageType, DTXTransportFlags
from pymobiledevice3.lockdown import DeviceClass, create_using_usbmux
from pymobiledevice3.osu.os_utils import get_os_utils
from pymobiledevice3.remote.remote_service_discovery import RemoteServiceDiscoveryService
from pymobiledevice3.restore import tss
from pymobiledevice3.services.amfi import AmfiService
from pymobiledevice3.services.cryptexd import (
    CryptexdService, DDI_CRYPTEX_IDENTIFIER, load_cryptex1_assets, require_ddi_cryptex_support,
)
from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
from pymobiledevice3.services.dvt.instruments.location_simulation import LocationSimulationService
from pymobiledevice3.services.mobile_image_mounter import (
    DeveloperDiskImageMounter,
    MobileImageMounterService,
    PersonalizedImageMounter,
    _developer_disk_image_path,
    _download_developer_disk_image,
    fetch_personalized_ddi,
    image_type_for_device,
    request_personalization_manifest,
    uses_cryptex_image,
    uses_personalized_image,
)
from pymobiledevice3.usbmux import select_devices_by_connection_type

LOG = logging.getLogger("parrot")
TUNNELD = ("127.0.0.1", 49151)
SERVICE_HOME = Path("/Library/Application Support/Parrot")
SERVICE_PLIST = Path("/Library/LaunchDaemons/app.parrot.tunneld.plist")
LISTING_LIMIT = 64 * 1024
LEASE_RENEWAL_INTERVAL = 15
MAX_PENDING = 32
LOCATION_SETS = ("set_location", "set_route_location")
WRITE_BARRIERS = ("clear_location", "fence_location_writes")
ROUTE_BIND = "bind_route_location"
MAX_REQUEST_BYTES = 16 * 1024
DROPPED_CHANNEL = (
    exc.ChannelClosedError, exc.ConnectionTerminatedError, exc.NotConnectedError,
    exc.InvalidConnectionError, ConnectionError, EOFError,
)
MISSING_DEVICE = (exc.NoDeviceConnectedError, exc.DeviceNotFoundError, exc.BadDevError)
LOCKED_DEVICE = (exc.PasswordRequiredError, exc.PasscodeRequiredError)
STATUS_UNAVAILABLE = (exc.LockdownError, exc.StartServiceError, exc.MessageNotSupportedError, *LOCKED_DEVICE)
DISCONNECTED = "The connection to your iPhone dropped. Reconnect it and try again."


class EngineError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def friendly_error(error, command):
    if isinstance(error, EngineError):
        return error
    # Cryptexd wraps both transport failures and timeouts in CryptexdError.
    cause = error.__cause__ if isinstance(error, exc.CryptexdError) else None
    if isinstance(error, (TimeoutError, requests.exceptions.Timeout, ReadTimeoutError)) or isinstance(cause, TimeoutError):
        return EngineError("timed_out", "The request took too long. Unlock your iPhone and try again.")
    if isinstance(error, (*DROPPED_CHANNEL, *MISSING_DEVICE)) or isinstance(cause, DROPPED_CHANNEL):
        return EngineError("device_disconnected", DISCONNECTED)
    if isinstance(error, LOCKED_DEVICE):
        return EngineError("device_locked", "Unlock your iPhone and try again.")
    if isinstance(error, (exc.NotTrustedError, exc.NotPairedError, exc.PairingError)):
        return EngineError("not_trusted", "Unlock your iPhone and choose Trust when asked. You can select your iPhone in Finder to start pairing.")
    if isinstance(error, exc.DeveloperModeIsNotEnabledError):
        return EngineError("developer_mode_off", "Turn on Developer Mode under Settings > Privacy & Security on your iPhone.")
    if isinstance(error, (exc.TunneldConnectionError, exc.RSDRequiredError, exc.RoutableTunnelRequiredError)):
        return EngineError("tunnel_not_running", "Check the iPhone connection service in Parrot Settings and reconnect your unlocked iPhone.")
    if command == "mount" or isinstance(error, (
        exc.NotMountedError, exc.DeveloperDiskImageNotFoundError, exc.DeveloperDiskImageServiceError,
    )) or (command in (*LOCATION_SETS, "clear_location") and isinstance(error, exc.InvalidServiceError)):
        return EngineError("ddi_mount_failed", "The iPhone's developer tools are unavailable. Check your internet connection, unlock your iPhone, and prepare developer tools again.")
    return EngineError("device_error", "Could not communicate with your iPhone. Unlock it, check the USB cable, and try again.")


def seconds_left(deadline_ms):
    remaining = (deadline_ms - time.time_ns() // 1_000_000) / 1000
    if remaining <= 0:
        raise TimeoutError()
    return remaining


@asynccontextmanager
async def usb_iphone(udid, usb_device_id=None):
    for device in await usb_devices():
        if device.serial.casefold() != udid.casefold() or (usb_device_id is not None and device.devid != usb_device_id):
            continue
        client = await create_using_usbmux(serial=device.serial, connection_type="USB", autopair=False)
        async with client:
            if (client.device_class == DeviceClass.IPHONE and client.identifier.casefold() == udid.casefold()
                    and (usb_device_id is None or client.service.mux_device.devid == usb_device_id)):
                yield client
                return
        break
    raise EngineError("device_disconnected", "The requested iPhone is not connected by USB. Reconnect it and try again.")


async def usb_devices():
    try:
        return await select_devices_by_connection_type("USB")
    except (PermissionError, exc.ConnectionFailedToUsbmuxdError) as error:
        raise EngineError(
            "device_error", "Parrot cannot access the Mac's USB device service. Try running it in Terminal."
        ) from error


def phone_summary(client):
    return {
        "udid": client.identifier,
        "name": client.all_values.get("DeviceName") or "iPhone",
        "ios_version": client.product_version,
    }


async def list_iphones():
    devices = []
    for device in await usb_devices():
        try:
            client = await create_using_usbmux(serial=device.serial, connection_type="USB", autopair=False)
        except (*MISSING_DEVICE, *DROPPED_CHANNEL):
            continue
        async with client:
            if client.device_class == DeviceClass.IPHONE:
                devices.append(phone_summary(client))
    return {"devices": devices}


async def developer_mode(client):
    if not client.paired or not client.has_developer_mode:
        return None
    try:
        return await client.get_developer_mode_status()
    except exc.InvalidConnectionError:
        raise
    except (exc.LockdownError, *LOCKED_DEVICE):
        return None


async def require_developer_access(client):
    if not client.paired:
        raise exc.NotPairedError()
    if await developer_mode(client) is False:
        raise exc.DeveloperModeIsNotEnabledError()


def usb_rsd_interfaces(udid):
    # Older macOS versions use Bonjour when IOKit cannot derive the private NCM address.
    # The scope still has to belong to this iPhone's physical USB interface.
    from ioregistry.exceptions import IORegistryException
    from ioregistry.ioentry import get_io_services_by_type

    serial = udid.replace("-", "").casefold()
    for entry in get_io_services_by_type("IOEthernetInterface"):
        try:
            device = entry.get_parent_by_type("IOService", "IOUSBHostDevice").properties
            name = entry.properties.get("BSD Name")
        except IORegistryException:
            continue
        usb_serial = device.get("USB Serial Number", "")
        if name and isinstance(usb_serial, str) and usb_serial.replace("-", "").casefold() == serial:
            yield name


def tunnel_server_uid(peer):
    getpeereid = ctypes.CDLL(None, use_errno=True).getpeereid
    getpeereid.argtypes = (ctypes.c_int, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint32))
    getpeereid.restype = ctypes.c_int
    uid, gid = ctypes.c_uint32(), ctypes.c_uint32()
    if getpeereid(peer.fileno(), ctypes.byref(uid), ctypes.byref(gid)) != 0:
        raise OSError(ctypes.get_errno(), "Could not verify the connection service")
    return uid.value


def managed_service_installed():
    return SERVICE_PLIST.exists() or (SERVICE_HOME / "runtime").exists()


def service_socket():
    return SERVICE_HOME / "run" / str(os.getuid()) / "tunnels.sock"


async def managed_tunnels(path):
    try:
        async with asyncio.timeout(1):
            reader, writer = await asyncio.open_unix_connection(path)
            try:
                if tunnel_server_uid(writer.get_extra_info("socket")) != 0:
                    raise exc.TunneldConnectionError()
                writer.write(b"L")
                await writer.drain()
                data = await reader.readuntil(b"\n")
                if len(data) > LISTING_LIMIT:
                    raise exc.TunneldConnectionError()
                listing = json.loads(data)
                if not isinstance(listing, dict):
                    raise exc.TunneldConnectionError()
                return listing
            finally:
                writer.close()
    except (OSError, TimeoutError, ValueError, asyncio.IncompleteReadError, asyncio.LimitOverrunError) as error:
        raise exc.TunneldConnectionError() from error


async def renew_tunnel_lease():
    while True:
        if managed_service_installed():
            try:
                await managed_tunnels(service_socket())
            except exc.TunneldConnectionError:
                pass
            else:
                await asyncio.sleep(LEASE_RENEWAL_INTERVAL)
                continue
        await asyncio.sleep(2)


def stock_tunnels():
    if os.environ.get("PARROT_DEV_TUNNELD") != "1":
        raise exc.TunneldConnectionError()
    try:
        with requests.Session() as session:
            session.trust_env = False
            with session.get(
                f"http://{TUNNELD[0]}:{TUNNELD[1]}/", timeout=1, allow_redirects=False, stream=True,
                headers={"X-Tunneld-Hops-Remaining": "0"},
            ) as response:
                if response.status_code != 200:
                    raise exc.TunneldConnectionError()
                data = response.raw.read(LISTING_LIMIT + 1, decode_content=True)
                if len(data) > LISTING_LIMIT:
                    raise exc.TunneldConnectionError()
                return json.loads(data)
    except (requests.RequestException, OSError, ValueError, ReadTimeoutError) as error:
        raise exc.TunneldConnectionError() from error


def tunnel_entry(tunnels, udid):
    return next((entries for key, entries in tunnels.items() if key.casefold() == udid), None)


async def find_tunnel(client, *, wait=0):
    udid = client.identifier.casefold()
    if managed_service_installed():
        loop = asyncio.get_running_loop()
        deadline = loop.time() + wait
        while True:
            entries = tunnel_entry(await managed_tunnels(service_socket()), udid)
            if entries is not None or loop.time() >= deadline:
                break
            await asyncio.sleep(min(0.25, max(0, deadline - loop.time())))
        if entries is None:
            return None
        if not isinstance(entries, dict):
            raise exc.TunneldConnectionError()
        host, port = entries.get("tunnel-address"), entries.get("tunnel-port")
        try:
            if not isinstance(host, str) or ipaddress.IPv6Address(host).is_multicast:
                raise ValueError()
        except ValueError as error:
            raise exc.TunneldConnectionError() from error
        if type(port) is not int or not 0 < port < 65536:
            raise exc.TunneldConnectionError()
        return await connect_tunnel(udid, host, port, name="Parrot USB")

    if os.environ.get("PARROT_DEV_TUNNELD") != "1":
        raise exc.TunneldConnectionError()
    tunnels = await asyncio.to_thread(stock_tunnels)
    if not isinstance(tunnels, dict):
        raise exc.TunneldConnectionError()
    entries = tunnel_entry(tunnels, udid)
    if entries is None:
        return None
    if not isinstance(entries, list):
        raise exc.TunneldConnectionError()
    usb_addresses = get_os_utils().usb_rsd_addresses() if entries else {}
    usb_address = next(
        (address for key, address in (usb_addresses or {}).items() if key.casefold() == udid), None,
    )
    usb_interfaces = set(usb_rsd_interfaces(udid)) if usb_addresses is None else set()
    for entry in entries:
        if not isinstance(entry, dict) or entry.get("origin") is not None:
            continue
        interface = entry.get("interface", "")
        # In 11.69.1 the listing's interface is the monitor's task key, not the utun name.
        usb = isinstance(interface, str) and (
            interface.casefold() == f"usbmux-{udid}-usb" or (usb_address is not None and interface == usb_address)
        )
        if not usb and usb_interfaces and isinstance(interface, str):
            address, _, scope = interface.partition("%")
            with suppress(ValueError):
                usb = scope in usb_interfaces and ipaddress.IPv6Address(address).is_link_local
        host, port = entry.get("tunnel-address"), entry.get("tunnel-port")
        if not usb or not isinstance(host, str) or type(port) is not int or not 0 < port < 65536:
            continue
        rsd = await connect_tunnel(udid, host, port, name=interface, auxiliary_metadata=entry.get("auxiliary-metadata"))
        if rsd is not None:
            return rsd
    return None


async def connect_tunnel(udid, host, port, **options):
    rsd = RemoteServiceDiscoveryService((host, port), **options)
    connected = False
    try:
        async with asyncio.timeout(2):
            await rsd.connect()
        connected = (rsd.udid or "").casefold() == udid
        return rsd if connected else None
    except (TimeoutError, OSError, *DROPPED_CHANNEL):
        return None
    finally:
        if not connected:
            with suppress(OSError, *DROPPED_CHANNEL):
                await rsd.close()


async def ddi_mounted(provider):
    async with MobileImageMounterService(provider) as mounter:
        return await mounter.is_image_mounted(image_type_for_device(provider))


async def developer_provider(stack, client):
    if not uses_personalized_image(client):
        return client
    # A newly acquired lease may need to wait for the first USB tunnel.
    rsd = await find_tunnel(client, wait=12)
    if rsd is None:
        raise exc.RSDRequiredError(client.identifier, client.product_version)
    stack.push_async_callback(rsd.close)
    return rsd


async def status(client):
    needs_tunnel = uses_personalized_image(client)
    rsd = None
    mounted = None
    async with AsyncExitStack() as stack:
        if needs_tunnel and client.paired:
            with suppress(exc.TunneldConnectionError):
                rsd = await find_tunnel(client, wait=3)
            if rsd is not None:
                stack.push_async_callback(rsd.close)
        if client.paired:
            try:
                mounted = await ddi_mounted(rsd or client)
            except exc.InvalidConnectionError:
                raise
            except STATUS_UNAVAILABLE:
                LOG.debug("Could not query the image mounter", exc_info=True)
        # An installed cryptex can be unmounted. Only the mounter can confirm readiness.
        return {
            **phone_summary(client),
            "paired": client.paired,
            "developer_mode_enabled": await developer_mode(client),
            "ddi_mounted": mounted,
            "tunnel_available": not needs_tunnel or rsd is not None,
        }


class BoundedHTTP:
    """HTTP adapter for the installed DDI repository and TSS modules."""

    def __init__(self, deadline_ms, progress=None, files=1):
        self.deadline_ms = deadline_ms
        self.progress = progress
        self.files = files
        self.completed = 0

    def get(self, url, **kwargs):
        return self.fetch("GET", url, **kwargs)

    def post(self, url, **kwargs):
        return self.fetch("POST", url, **kwargs)

    def fetch(self, method, url, **kwargs):
        remaining = seconds_left(self.deadline_ms)
        with requests.request(
            method, url, stream=True, timeout=(min(5, remaining), min(10, remaining)), **kwargs
        ) as response:
            content = bytearray()
            length = response.headers.get("Content-Length")
            total = int(length) if length and length.isdecimal() else 0
            last_fraction = 0.0
            if response.ok:
                while True:
                    seconds_left(self.deadline_ms)
                    chunk = response.raw.read1(64 * 1024, decode_content=True)
                    if not chunk:
                        break
                    content.extend(chunk)
                    if self.progress and total:
                        fraction = min(1, len(content) / total)
                        if fraction - last_fraction >= 0.05:
                            self.progress(0.8 * (self.completed + fraction) / self.files)
                            last_fraction = fraction
            self.completed += 1
            return SimpleNamespace(
                content=bytes(content), status_code=response.status_code, headers=response.headers,
            )


class MountWorker:
    """Run one host-only preparation at a time, including after cancellation."""

    def __init__(self):
        self.work = None
        self.lock = asyncio.Lock()

    async def run(self, operation, deadline_ms):
        async with self.lock:
            return await self.run_exclusively(operation, deadline_ms)

    async def run_exclusively(self, operation, deadline_ms):
        if self.work is not None and not self.work.done():
            await asyncio.shield(self.work)
        seconds_left(deadline_ms)
        loop = asyncio.get_running_loop()
        result = loop.create_future()
        self.work = result

        def execute():
            try:
                outcome = (operation(), None)
            except Exception as error:
                outcome = (None, error)
            with suppress(RuntimeError):  # The helper may have exited while the download was busy.
                loop.call_soon_threadsafe(result.set_result, outcome)

        Thread(target=execute, daemon=True, name="parrot-mount").start()
        value, error = await asyncio.shield(result)
        if error is not None:
            raise error
        return value


def prepare_image(kind, ios_version, http):
    # The pinned repository's HTTP calls have no timeout. Scope the adapter to host-only work.
    with patch.object(ddi_repository, "requests", http):
        if kind == "cryptex":
            return load_cryptex1_assets()
        if kind == "personalized":
            image, manifest, trust_cache = fetch_personalized_ddi()
            payload = image.read_bytes()
            return payload, manifest.read_bytes(), trust_cache.read_bytes(), hashlib.sha384(payload).digest()

        version = Version(ios_version)
        release = f"{version.major}.{version.minor}"
        image = _developer_disk_image_path(Path("/Applications/Xcode.app"), release)
        if not image.exists():
            image = _developer_disk_image_path(get_home_folder() / "Xcode.app", release)
        signature = image.with_suffix(".dmg.signature")
        if not image.exists() or not signature.exists():
            _download_developer_disk_image(release, image, signature)
        return image.read_bytes(), signature.read_bytes()


def sign_request(make_request, deadline_ms):
    # The pinned TSS client joins its own executor on cancellation. Keep that join off the main loop.
    with patch.object(tss, "requests", BoundedHTTP(deadline_ms)):
        return asyncio.run(make_request())


async def install_cryptex(open_provider, assets, worker, deadline_ms):
    async with open_provider() as provider:
        if await ddi_mounted(provider):
            return
        require_ddi_cryptex_support(provider.product_version, provider.udid)
        async with CryptexdService(provider) as cryptex:
            identifiers = await cryptex.read_personalization_identifiers()
            nonce = await cryptex.cryptex_nonce(assets.nonce_domain)

    async def ticket_request():
        request = tss.TSSRequest()
        request.add_cryptex1_tags(assets.build_identity, identifiers, nonce)
        return await request.send_receive()

    ticket = await worker.run(lambda: sign_request(ticket_request, deadline_ms), deadline_ms)
    signature = ticket.get("Cryptex1,Ticket") or ticket["ApImg4Ticket"]
    if not signature:
        raise exc.CryptexdError("Apple did not return a developer disk image ticket.")

    async with open_provider() as provider:
        if await ddi_mounted(provider):
            return
        async with CryptexdService(provider) as cryptex:
            if await cryptex.cryptex_nonce(assets.nonce_domain) != nonce:
                raise exc.CryptexdError("The developer disk image nonce changed while waiting for its ticket.")
            installed = await cryptex.copy_installed()
            seconds_left(deadline_ms)
            if any(item.identifier == DDI_CRYPTEX_IDENTIFIER for item in installed):
                await cryptex.uninstall(DDI_CRYPTEX_IDENTIFIER)
            await cryptex.install(
                assets.image, assets.trustcache, signature,
                assets.info, assets.volumehash, assets.cryptex1_properties,
            )
        await verify_mount(provider)


async def personalized_ticket(open_provider, assets, worker, deadline_ms):
    _, build_manifest, _, digest = assets
    async with open_provider() as provider, PersonalizedImageMounter(provider) as mounter:
        if await mounter.is_image_mounted(image_type_for_device(provider)):
            return None
        try:
            return await mounter.query_personalization_manifest("DeveloperDiskImage", digest)
        except exc.MissingManifestError:
            await mounter.close()
        identifiers = await mounter.query_personalization_identifiers()
        nonce = await mounter.query_nonce("DeveloperDiskImage")
        ecid = provider.ecid

    async def ticket_request():
        return await request_personalization_manifest(plistlib.loads(build_manifest), identifiers, ecid, nonce)

    return await worker.run(lambda: sign_request(ticket_request, deadline_ms), deadline_ms)


async def install_image(open_provider, mounter_type, payload, ticket, extras, deadline_ms):
    async with open_provider() as provider:
        async with mounter_type(provider) as mounter:
            if await mounter.is_image_mounted(image_type_for_device(provider)):
                return
            try:
                seconds_left(deadline_ms)
                await mounter.upload_image(mounter.IMAGE_TYPE, payload, ticket)
                seconds_left(deadline_ms)
                await mounter.mount_image(mounter.IMAGE_TYPE, ticket, extras=extras)
            except exc.AlreadyMountedError:
                pass
        await verify_mount(provider)


async def verify_mount(provider):
    if not await ddi_mounted(provider):
        raise exc.NotMountedError()


async def mount_image(open_provider, worker, deadline_ms, progress):
    async with open_provider() as provider:
        if await ddi_mounted(provider):
            progress(1.0)
            return
        personalized = uses_personalized_image(provider)
        cryptex = uses_cryptex_image(provider)
        ios_version = provider.product_version

    kind, files = ("cryptex", 5) if cryptex else ("personalized", 3) if personalized else ("classic", 2)
    loop = asyncio.get_running_loop()
    progress(None)
    http = BoundedHTTP(deadline_ms, lambda fraction: loop.call_soon_threadsafe(progress, fraction), files)
    assets = await worker.run(lambda: prepare_image(kind, ios_version, http), deadline_ms)
    progress(0.8)
    if cryptex:
        await install_cryptex(open_provider, assets, worker, deadline_ms)
    elif personalized:
        ticket = await personalized_ticket(open_provider, assets, worker, deadline_ms)
        if ticket is not None:
            payload, _, trust_cache, _ = assets
            await install_image(
                open_provider, PersonalizedImageMounter, payload, ticket, {"ImageTrustCache": trust_cache}, deadline_ms,
            )
    else:
        payload, ticket = assets
        await install_image(open_provider, DeveloperDiskImageMounter, payload, ticket, None, deadline_ms)
    progress(1.0)


class DeviceCommands:
    """Serialize access to one device and give waiting clears the next turn."""

    def __init__(self):
        self.condition = asyncio.Condition()
        self.running = False
        self.waiting_clears = 0
        self.write_epoch = 0

    @asynccontextmanager
    async def hold(self, *, clear=False):
        async with self.condition:
            self.waiting_clears += clear
            try:
                await self.condition.wait_for(lambda: not self.running and (clear or not self.waiting_clears))
                self.running = True
            finally:
                self.waiting_clears -= clear
                self.condition.notify_all()
        try:
            yield
        finally:
            async with self.condition:
                self.running = False
                self.condition.notify_all()


def coordinate(request, key, limit):
    value = request.get(key)
    if type(value) not in (int, float) or not -limit <= value <= limit:
        raise EngineError("invalid_coordinates", "Enter a latitude from -90 to 90 and a longitude from -180 to 180.")
    return float(value)


class LocationWriteMessage(DTXMessage):
    def __init__(self, channel_code, lat, lon, before_send):
        super().__init__(type=DTXMessageType.DISPATCH, channel_code=channel_code,
                         transport_flags=DTXTransportFlags.EXPECTS_REPLY)
        self.payload = "simulateLocationWithLatitude:longitude:"
        self.aux = (lat, lon)
        self.before_send = before_send

    def chunks(self):
        chunks = super().chunks()
        # pymobiledevice3 11.69.1 serializes here under its DTX send lock. This
        # small, single-fragment message goes to writer.write without yielding.
        self.before_send()
        return chunks


class LocationChannel(LocationSimulationService):
    closed = False
    report_loss = None

    async def send_location(self, lat, lon, before_send):
        channel = self._channel
        channel._check_open()
        message = LocationWriteMessage(channel.code, lat, lon, before_send)
        try:
            await channel._connection._send_message(message)
        except DTXProtocolError as error:
            if isinstance(error.__cause__, (EngineError, TimeoutError, *DROPPED_CHANNEL)):
                raise error.__cause__ from None
            raise
        await channel._unwrap_reply(message.identifier, self.IDENTIFIER)

    def on_closed(self, reason=""):
        self.closed = True
        if self.report_loss is not None:
            self.report_loss(reason)


@dataclass
class LocationSession:
    udid: str
    stack: AsyncExitStack
    channel: LocationChannel
    request_id: int
    usb_device_id: int
    watchers: tuple[asyncio.Task, ...] = ()
    lost: bool = False


class Engine:
    def __init__(self, emit):
        self.emit = emit
        self.session = None
        self.held_udid = None
        self.setting_location = False
        # A sent write may have taken effect even if its reply was lost.
        self.uncertain_locations = set()
        self.last_applied_location = {}
        self.route_watchers = {}
        self.device_commands = WeakValueDictionary()
        self.location_commands = DeviceCommands()
        self.mounting = set()
        self.mount_worker = MountWorker()

    def commands_for(self, udid):
        key = udid.casefold()
        commands = self.device_commands.get(key)
        if commands is None:
            commands = self.device_commands[key] = DeviceCommands()
        return commands

    @asynccontextmanager
    async def mount_provider(self, udid):
        async with self.commands_for(udid).hold(), AsyncExitStack() as stack:
            client = await stack.enter_async_context(usb_iphone(udid))
            await require_developer_access(client)
            yield await developer_provider(stack, client)

    @asynccontextmanager
    async def open_location(self, udid, usb_device_id=None):
        async with AsyncExitStack() as stack:
            client = await stack.enter_async_context(usb_iphone(udid, usb_device_id))
            await require_developer_access(client)
            provider = await developer_provider(stack, client)
            dvt = await stack.enter_async_context(DvtProvider(provider))
            channel = await stack.enter_async_context(await dvt.dtx.open_channel(LocationChannel))
            yield channel, dvt.dtx, client.service.mux_device.devid

    def session_lost(self, session, detail):
        if self.session is session and not session.lost:
            session.lost = True
            LOG.info("Location channel closed: %s", detail)
            # Only a standalone set can retry a dropped channel.
            if not self.setting_location:
                self.emit({
                    "event": "session_lost", "id": session.request_id,
                    "udid": session.udid, "reason": DISCONNECTED,
                })

    async def watch_transport(self, session, connection):
        await connection.wait_disconnected()
        self.session_lost(session, "DTX transport disconnected")

    async def attachment_connected(self, udid, usb_device_id):
        try:
            async with asyncio.timeout(2):
                connected = await usb_devices()
        except (TimeoutError, OSError, EngineError, exc.MuxException):
            connected = []
        return any(device.devid == usb_device_id and device.serial.casefold() == udid.casefold()
                   for device in connected)

    async def session_has_usb(self, session):
        if await self.attachment_connected(session.udid, session.usb_device_id):
            return not session.lost
        self.session_lost(session, "USB detached")
        return False

    async def watch_usb(self, session):
        while await self.session_has_usb(session):
            await asyncio.sleep(0.5)

    def stop_watching_route(self, udid):
        watcher = self.route_watchers.pop(udid.casefold(), None)
        if watcher is not None:
            watcher.cancel()

    async def watch_route_attachment(self, udid, device_id, request_id):
        while await self.attachment_connected(udid, device_id):
            await asyncio.sleep(0.5)
        self.route_watchers.pop(udid.casefold(), None)
        self.emit({"event": "session_lost", "id": request_id, "udid": udid, "reason": DISCONNECTED})

    async def close_session(self):
        session, self.session = self.session, None
        if session is not None:
            for watcher in session.watchers:
                watcher.cancel()
            session.channel.report_loss = None
            with suppress(*DROPPED_CHANNEL):
                await session.stack.aclose()

    async def set_location(self, udid, lat, lon, request_id, deadline_ms, check_current, *,
                           route_device_id=None, previous_id=None):
        if self.held_udid is not None:
            if self.held_udid.casefold() != udid.casefold():
                raise EngineError("device_error", "Clear the location on the iPhone already simulating before selecting another iPhone.")
            udid = self.held_udid

        session = self.session
        if previous_id is not None:
            if (session is None or session.lost or session.channel.closed
                    or session.request_id != previous_id or session.udid.casefold() != udid.casefold()):
                raise EngineError("device_disconnected", DISCONNECTED)

        # A standalone teleport can retry. An active route must fail on channel loss.
        attempts = 1 if route_device_id is not None else 2
        for attempt in range(attempts):
            check_current()
            if self.session is not None and (self.session.lost or self.session.udid.casefold() != udid.casefold()):
                await self.close_session()
            if self.session is None:
                async with AsyncExitStack() as stack:
                    channel, connection, device_id = await stack.enter_async_context(
                        self.open_location(udid, route_device_id),
                    )
                    seconds_left(deadline_ms)
                    session = LocationSession(udid, stack.pop_all(), channel, request_id, device_id)
                    self.session = session
                    channel.report_loss = lambda detail, current=session: self.session_lost(current, detail)
                    session.watchers = (
                        asyncio.create_task(self.watch_transport(session, connection)),
                        asyncio.create_task(self.watch_usb(session)),
                    )

            seconds_left(deadline_ms)
            session = self.session
            if route_device_id is not None and session.usb_device_id != route_device_id:
                raise EngineError("device_disconnected", DISCONNECTED)
            sent = False
            acknowledged = False

            def before_send():
                nonlocal sent
                check_current()
                seconds_left(deadline_ms)
                if session.lost or session.channel.closed:
                    raise exc.ChannelClosedError()
                session.request_id = request_id
                self.held_udid = session.udid
                sent = True

            try:
                if session.channel.closed or not await self.session_has_usb(session):
                    raise exc.ChannelClosedError()
                await session.channel.send_location(lat, lon, before_send)
                if session.lost:
                    raise exc.ChannelClosedError()
                acknowledged = True
                if route_device_id is not None:
                    self.stop_watching_route(udid)
                self.uncertain_locations.discard(udid.casefold())
                return
            except (DTXNsError, exc.UnrecognizedSelectorError):
                acknowledged = True
                raise
            except DROPPED_CHANNEL:
                self.session_lost(session, "Location command lost its channel")
                if attempt == attempts - 1:
                    raise
            finally:
                if sent and not acknowledged:
                    self.uncertain_locations.add(udid.casefold())

    async def clear_location(self, udid, deadline_ms):
        clearing_held = self.held_udid is not None and self.held_udid.casefold() == udid.casefold()
        if clearing_held:
            udid = self.held_udid
            session = self.session
            if session is not None:
                try:
                    if not session.lost and not session.channel.closed and await self.session_has_usb(session):
                        seconds_left(deadline_ms)
                        await session.channel.stop_location_simulation()
                        self.held_udid = None
                except DROPPED_CHANNEL:
                    self.session_lost(session, "Clear command lost its channel")
                finally:
                    await self.close_session()
                if self.held_udid is None:
                    return

        async with self.open_location(udid) as (channel, _, _):
            seconds_left(deadline_ms)
            await channel.stop_location_simulation()
            if clearing_held:
                self.held_udid = None

    async def shutdown(self, udid, deadline_ms):
        for watcher in self.route_watchers.values():
            watcher.cancel()
        self.route_watchers.clear()
        try:
            target = self.held_udid or udid
            if target is not None:
                await self.clear_location(target, deadline_ms)
            if udid is not None and target.casefold() != udid.casefold():
                await self.clear_location(udid, deadline_ms)
        finally:
            await self.close_session()

    def location_write_order(self, request):
        command, udid = request.get("cmd"), request.get("udid")
        if command not in (ROUTE_BIND, *LOCATION_SETS, *WRITE_BARRIERS) or not isinstance(udid, str) or not udid.strip():
            return None
        commands = self.commands_for(udid)
        if command in WRITE_BARRIERS:
            commands.write_epoch += 1
            self.stop_watching_route(udid)
        return commands, commands.write_epoch

    async def dispatch(self, request, deadline_ms, write_order=None):
        command = request.get("cmd")
        if command == "ping":
            return {"pong": True}
        if command == "devices":
            return await list_iphones()
        if command not in ("status", "mount", "reveal_developer_mode", ROUTE_BIND, *LOCATION_SETS, *WRITE_BARRIERS):
            raise EngineError("unknown_command", "This command is not supported.")
        udid = request.get("udid")
        if not isinstance(udid, str) or not udid.strip():
            raise EngineError("invalid_request", "Provide a valid iPhone identifier.")

        if command == "mount":
            key = udid.casefold()
            if key in self.mounting:
                raise EngineError("timed_out", "Parrot is already preparing this iPhone.")
            self.mounting.add(key)
            reporting = True

            def progress(fraction):
                if reporting and deadline_ms > time.time_ns() // 1_000_000:
                    self.emit({"event": "progress", "id": request["id"], "fraction": fraction})

            try:
                await mount_image(lambda: self.mount_provider(udid), self.mount_worker, deadline_ms, progress)
                return {"ddi_mounted": True}
            finally:
                reporting = False
                self.mounting.remove(key)

        # The reader captures the epoch in wire order before any command can wait.
        commands, write_epoch = write_order or self.location_write_order(request) or (self.commands_for(udid), None)

        def check_current():
            if write_epoch != commands.write_epoch:
                raise EngineError("cancelled", "A newer location command cancelled this write.")

        if command == "fence_location_writes":
            # A readiness check can hold the device lock with no set executing.
            async with self.location_commands.hold(clear=True):
                key = udid.casefold()
                return {
                    "location_uncertain": key in self.uncertain_locations,
                    "last_applied_request_id": self.last_applied_location.get(key),
                }

        clearing = command == "clear_location"
        async with commands.hold(clear=clearing):
            if command == ROUTE_BIND:
                check_current()
                devices = await usb_devices()
                check_current()
                for device in devices:
                    if device.serial.casefold() == udid.casefold():
                        self.stop_watching_route(udid)
                        self.route_watchers[udid.casefold()] = asyncio.create_task(
                            self.watch_route_attachment(udid, device.devid, request["id"]),
                        )
                        return {"usb_device_id": device.devid}
                raise EngineError("device_disconnected", DISCONNECTED)
            if command in (*LOCATION_SETS, "clear_location"):
                async with self.location_commands.hold(clear=clearing):
                    if clearing:
                        await self.clear_location(udid, deadline_ms)
                        self.uncertain_locations.discard(udid.casefold())
                        self.last_applied_location.pop(udid.casefold(), None)
                    else:
                        check_current()
                        lat, lon = coordinate(request, "lat", 90), coordinate(request, "lon", 180)
                        route = command == "set_route_location"
                        route_device_id = request.get("usb_device_id") if route else None
                        if route and type(route_device_id) is not int:
                            raise EngineError("invalid_request", "Provide a valid USB attachment identifier.")
                        previous_id = request.get("previous_location_id") if route else None
                        if previous_id is not None and type(previous_id) is not int:
                            raise EngineError("invalid_request", "Provide a valid location session identifier.")
                        self.setting_location = not route
                        try:
                            await self.set_location(
                                udid, lat, lon, request["id"], deadline_ms, check_current,
                                route_device_id=route_device_id, previous_id=previous_id,
                            )
                            self.last_applied_location[udid.casefold()] = request["id"]
                        finally:
                            self.setting_location = False
                    return {}

            async with usb_iphone(udid) as client:
                if command == "status":
                    return await status(client)
                if not client.paired:
                    raise exc.NotPairedError()
                seconds_left(deadline_ms)
                await AmfiService(client).reveal_developer_mode_option_in_ui()
                return {}


def error_response(request_id, error):
    return {"id": request_id, "ok": False, "error": {"code": error.code, "message": str(error)}}


async def serve(input_fd, output_fd):
    loop = asyncio.get_running_loop()
    stopped = asyncio.Event()
    active = set()
    input_buffer = bytearray()
    outgoing = deque()
    drained = asyncio.Event()
    shutdown_request = None

    def flush():
        try:
            while outgoing:
                line = outgoing[0]
                written = os.write(output_fd, line)
                if written < len(line):
                    outgoing[0] = line[written:]
                else:
                    outgoing.popleft()
        except BlockingIOError:
            loop.add_writer(output_fd, flush)
            return
        except OSError:
            stopped.set()
        loop.remove_writer(output_fd)
        drained.set()

    def emit(message, *, final=False):
        if stopped.is_set() and not final:
            return
        if len(outgoing) >= MAX_PENDING * 2:
            stopped.set()
            return
        drained.clear()
        outgoing.append(json.dumps(message, allow_nan=False).encode() + b"\n")
        flush()

    def receive():
        nonlocal shutdown_request
        try:
            chunk = os.read(input_fd, 4096)
        except BlockingIOError:
            return
        except OSError:
            chunk = b""
        if not chunk:
            loop.remove_reader(input_fd)
            stopped.set()
            return
        input_buffer.extend(chunk)
        while not stopped.is_set() and (newline := input_buffer.find(b"\n")) >= 0:
            line = bytes(input_buffer[:newline])
            del input_buffer[:newline + 1]
            if len(line) > MAX_REQUEST_BYTES:
                stopped.set()
                break
            try:
                request = json.loads(line)
                if not isinstance(request, dict) or type(request.get("id")) is not int:
                    raise ValueError()
            except (ValueError, RecursionError):
                emit(error_response(None, EngineError("invalid_request", "Send a JSON object with an integer request ID.")))
                continue
            if request.get("cmd") == "shutdown":
                udid, deadline_ms = request.get("udid"), request.get("deadline_ms")
                if (udid is not None and (not isinstance(udid, str) or not udid.strip())) or (
                    type(deadline_ms) is not int or not -(2**63) <= deadline_ms < 2**63
                ):
                    emit(error_response(request["id"], EngineError("invalid_request", "Invalid cleanup request.")))
                    continue
                shutdown_request = request
                loop.remove_reader(input_fd)
                stopped.set()
                break
            write_order = engine.location_write_order(request)
            command = request.get("cmd")
            limit = MAX_PENDING + (command == "clear_location")
            if command != "fence_location_writes" and len(active) >= limit:
                emit(error_response(request["id"], EngineError("timed_out", "Parrot is busy. Try again in a moment.")))
                continue
            task = asyncio.create_task(process_request(request, write_order))
            active.add(task)
            task.add_done_callback(active.discard)
        if len(input_buffer) > MAX_REQUEST_BYTES:
            stopped.set()

    engine = Engine(emit)

    async def process_request(request, write_order):
        if stopped.is_set():
            return
        request_id = request["id"]
        command = request.get("cmd")
        deadline_ms = request.get("deadline_ms")
        try:
            if type(deadline_ms) is not int or not -(2**63) <= deadline_ms < 2**63:
                raise EngineError("invalid_request", "Provide a valid request deadline.")
            async with asyncio.timeout(seconds_left(deadline_ms)):
                data = await engine.dispatch(request, deadline_ms, write_order)
            emit({"id": request_id, "ok": True, "data": data})
        except Exception as error:
            if not isinstance(error, (EngineError, TimeoutError)):
                LOG.warning("%s failed: %s: %s", command, type(error).__name__, error)
            emit(error_response(request_id, friendly_error(error, command)))

    os.set_blocking(input_fd, False)
    os.set_blocking(output_fd, False)
    loop.add_reader(input_fd, receive)
    try:
        await stopped.wait()
    finally:
        stopped.set()
        loop.remove_reader(input_fd)
        # Drop queued commands and cancel active work before clearing on this connection.
        remaining = set(active)
        for task in remaining:
            task.cancel()
        deadline_ms = shutdown_request["deadline_ms"] if shutdown_request else time.time_ns() // 1_000_000 + 7000
        target = shutdown_request.get("udid") if shutdown_request else None
        try:
            async with asyncio.timeout(seconds_left(deadline_ms)):
                if remaining:
                    await asyncio.wait(remaining)
                await engine.shutdown(target, deadline_ms)
            if shutdown_request:
                emit({"id": shutdown_request["id"], "ok": True, "data": {}}, final=True)
        except Exception as error:
            LOG.warning("Could not clear the location on exit: %s", error)
            if shutdown_request:
                emit(error_response(shutdown_request["id"], friendly_error(error, "clear_location")), final=True)
        if outgoing:
            with suppress(TimeoutError):
                async with asyncio.timeout(seconds_left(deadline_ms)):
                    await drained.wait()
        loop.remove_writer(output_fd)


async def run(input_fd, output_fd):
    async with asyncio.TaskGroup() as tasks:
        lease = tasks.create_task(renew_tunnel_lease())
        try:
            await serve(input_fd, output_fd)
        finally:
            lease.cancel()


if __name__ == "__main__":
    logging.basicConfig(level=logging.WARNING, stream=sys.stderr)
    input_fd = sys.stdin.fileno()
    output_fd = sys.stdout.fileno()
    with redirect_stdout(sys.stderr):
        asyncio.run(run(input_fd, output_fd))
