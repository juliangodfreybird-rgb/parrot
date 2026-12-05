"""Parrot's USB device and location session, served as newline-delimited JSON."""

import asyncio
from collections import deque
from contextlib import AsyncExitStack, asynccontextmanager, redirect_stdout, suppress
from dataclasses import dataclass
import hashlib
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

from developer_disk_image import repo as ddi_repository
from packaging.version import Version
import requests
from urllib3.exceptions import ReadTimeoutError

from pymobiledevice3 import exceptions as exc
from pymobiledevice3.common import get_home_folder
from pymobiledevice3.lockdown import DeviceClass, create_using_usbmux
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
from pymobiledevice3.tunneld.api import get_tunneld_device_by_udid
from pymobiledevice3.usbmux import select_devices_by_connection_type

LOG = logging.getLogger("parrot")
TUNNELD = ("127.0.0.1", 49151)
MAX_PENDING = 32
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
        return EngineError("tunnel_not_running", "Start the developer tunnel and reconnect your unlocked iPhone.")
    if command == "mount" or isinstance(error, (
        exc.NotMountedError, exc.DeveloperDiskImageNotFoundError, exc.DeveloperDiskImageServiceError,
    )) or (command in ("set_location", "clear_location") and isinstance(error, exc.InvalidServiceError)):
        return EngineError("ddi_mount_failed", "The iPhone's developer tools are unavailable. Check your internet connection, unlock your iPhone, and prepare developer tools again.")
    return EngineError("device_error", "Could not communicate with your iPhone. Unlock it, check the USB cable, and try again.")


def seconds_left(deadline_ms):
    remaining = (deadline_ms - time.time_ns() // 1_000_000) / 1000
    if remaining <= 0:
        raise TimeoutError()
    return remaining


@asynccontextmanager
async def usb_iphone(udid):
    for device in await usb_devices():
        if device.serial.casefold() != udid.casefold():
            continue
        client = await create_using_usbmux(serial=device.serial, connection_type="USB", autopair=False)
        async with client:
            if client.device_class == DeviceClass.IPHONE and client.identifier.casefold() == udid.casefold():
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


async def find_tunnel(client):
    rsd = await get_tunneld_device_by_udid(client.identifier, TUNNELD)
    if rsd is not None and (rsd.udid or "").casefold() != client.identifier.casefold():
        await rsd.close()
        raise exc.DeviceNotFoundError(client.identifier)
    return rsd


async def developer_provider(stack, client):
    if not uses_personalized_image(client):
        return client
    rsd = await find_tunnel(client)
    if rsd is None:
        raise exc.RSDRequiredError(client.identifier, client.product_version)
    stack.push_async_callback(rsd.close)
    return rsd


async def status(client):
    needs_tunnel = uses_personalized_image(client)
    rsd = None
    mounted = None
    async with AsyncExitStack() as stack:
        if needs_tunnel:
            with suppress(exc.TunneldConnectionError):
                rsd = await find_tunnel(client)
            if rsd is not None:
                stack.push_async_callback(rsd.close)
        if client.paired:
            try:
                async with MobileImageMounterService(rsd or client) as mounter:
                    mounted = await mounter.is_image_mounted(image_type_for_device(client))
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

    async def run(self, operation, deadline_ms):
        if self.work is not None:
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


async def mount_cryptex(provider, assets, worker, deadline_ms):
    require_ddi_cryptex_support(provider.product_version, provider.udid)
    async with CryptexdService(provider) as cryptex:
        installed = await cryptex.copy_installed()
        if any(item.identifier == DDI_CRYPTEX_IDENTIFIER for item in installed):
            seconds_left(deadline_ms)
            await cryptex.uninstall(DDI_CRYPTEX_IDENTIFIER)

        identifiers = await cryptex.read_personalization_identifiers()
        nonce = await cryptex.cryptex_nonce(assets.nonce_domain)

        async def ticket_request():
            request = tss.TSSRequest()
            request.add_cryptex1_tags(assets.build_identity, identifiers, nonce)
            return await request.send_receive()

        ticket = await worker.run(lambda: sign_request(ticket_request, deadline_ms), deadline_ms)
        seconds_left(deadline_ms)
        await cryptex.install(
            assets.image, assets.trustcache, ticket.get("Cryptex1,Ticket") or ticket["ApImg4Ticket"],
            assets.info, assets.volumehash, assets.cryptex1_properties,
        )
        if not any(item.identifier == DDI_CRYPTEX_IDENTIFIER for item in await cryptex.copy_installed()):
            raise exc.CryptexdError("The developer disk image cryptex did not appear after install.")


async def mount_image(provider, worker, deadline_ms, progress):
    personalized = uses_personalized_image(provider)
    cryptex = uses_cryptex_image(provider)
    mounter_type = PersonalizedImageMounter if personalized else DeveloperDiskImageMounter
    async with mounter_type(provider) as mounter:
        await mounter.raise_if_cannot_mount()

    kind, files = ("cryptex", 5) if cryptex else ("personalized", 3) if personalized else ("classic", 2)
    loop = asyncio.get_running_loop()
    progress(None)
    http = BoundedHTTP(deadline_ms, lambda fraction: loop.call_soon_threadsafe(progress, fraction), files)
    ios_version = provider.product_version
    assets = await worker.run(lambda: prepare_image(kind, ios_version, http), deadline_ms)
    seconds_left(deadline_ms)
    progress(0.8)
    if cryptex:
        await mount_cryptex(provider, assets, worker, deadline_ms)
    else:
        async with mounter_type(provider) as mounter:
            extras = None
            if personalized:
                payload, build_manifest, trust_cache, digest = assets
                extras = {"ImageTrustCache": trust_cache}
                try:
                    ticket = await mounter.query_personalization_manifest("DeveloperDiskImage", digest)
                except exc.MissingManifestError:
                    await mounter.close()
                    identifiers = await mounter.query_personalization_identifiers()
                    nonce = await mounter.query_nonce("DeveloperDiskImage")
                    ecid = provider.ecid

                    async def ticket_request():
                        return await request_personalization_manifest(
                            plistlib.loads(build_manifest), identifiers, ecid, nonce,
                        )

                    ticket = await worker.run(lambda: sign_request(ticket_request, deadline_ms), deadline_ms)
            else:
                payload, ticket = assets
            seconds_left(deadline_ms)
            await mounter.upload_image(mounter.IMAGE_TYPE, payload, ticket)
            seconds_left(deadline_ms)
            await mounter.mount_image(mounter.IMAGE_TYPE, ticket, extras=extras)
    progress(1.0)


def coordinate(request, key, limit):
    value = request.get(key)
    if type(value) not in (int, float) or not -limit <= value <= limit:
        raise EngineError("invalid_coordinates", "Enter a latitude from -90 to 90 and a longitude from -180 to 180.")
    return float(value)


class LocationChannel(LocationSimulationService):
    closed = False
    report_loss = None

    def on_closed(self, reason=""):
        self.closed = True
        if self.report_loss is not None:
            self.report_loss(reason)


@dataclass
class LocationSession:
    udid: str
    stack: AsyncExitStack
    channel: LocationChannel
    watcher: asyncio.Task | None = None
    lost: bool = False


class Engine:
    def __init__(self, emit):
        self.emit = emit
        self.session = None
        self.held_udid = None
        self.mount_worker = MountWorker()

    @asynccontextmanager
    async def open_location(self, udid):
        async with AsyncExitStack() as stack:
            client = await stack.enter_async_context(usb_iphone(udid))
            await require_developer_access(client)
            provider = await developer_provider(stack, client)
            dvt = await stack.enter_async_context(DvtProvider(provider))
            channel = await stack.enter_async_context(await dvt.dtx.open_channel(LocationChannel))
            yield channel, dvt.dtx

    def session_lost(self, session, detail):
        if self.session is session and not session.lost:
            session.lost = True
            LOG.info("Location channel closed: %s", detail)
            self.emit({"event": "session_lost", "udid": session.udid, "reason": DISCONNECTED})

    async def watch_transport(self, session, connection):
        await connection.wait_disconnected()
        self.session_lost(session, "DTX transport disconnected")

    async def close_session(self):
        session, self.session = self.session, None
        if session is not None:
            session.watcher.cancel()
            session.channel.report_loss = None
            with suppress(*DROPPED_CHANNEL):
                await session.stack.aclose()

    async def set_location(self, udid, lat, lon, deadline_ms):
        if self.held_udid is not None:
            if self.held_udid.casefold() != udid.casefold():
                raise EngineError("device_error", "Clear the location on the iPhone already simulating before selecting another iPhone.")
            udid = self.held_udid

        # Retry once after a dropped channel, using the same phone.
        for attempt in range(2):
            if self.session is not None and self.session.lost:
                await self.close_session()
            if self.session is None:
                async with AsyncExitStack() as stack:
                    channel, connection = await stack.enter_async_context(self.open_location(udid))
                    seconds_left(deadline_ms)
                    session = LocationSession(udid, stack.pop_all(), channel)
                    self.session = session
                    channel.report_loss = lambda detail, current=session: self.session_lost(current, detail)
                    session.watcher = asyncio.create_task(self.watch_transport(session, connection))

            seconds_left(deadline_ms)
            session = self.session
            # iOS may apply the set before a reply arrives, or before stdout delivers it.
            self.held_udid = session.udid
            try:
                if session.channel.closed:
                    raise exc.ChannelClosedError()
                await session.channel.simulate_location_with_latitude_longitude_(lat, lon)
                return
            except DROPPED_CHANNEL:
                self.session_lost(session, "Location command lost its channel")
                if attempt:
                    raise

    async def clear_location(self, udid, deadline_ms):
        clearing_held = self.held_udid is not None and self.held_udid.casefold() == udid.casefold()
        if clearing_held:
            udid = self.held_udid
            session = self.session
            if session is not None:
                try:
                    if not session.lost and not session.channel.closed:
                        seconds_left(deadline_ms)
                        await session.channel.stop_location_simulation()
                        self.held_udid = None
                except DROPPED_CHANNEL:
                    self.session_lost(session, "Clear command lost its channel")
                finally:
                    await self.close_session()
                if self.held_udid is None:
                    return

        async with self.open_location(udid) as (channel, _):
            seconds_left(deadline_ms)
            await channel.stop_location_simulation()
            if clearing_held:
                self.held_udid = None

    async def shutdown(self, deadline_ms):
        try:
            if self.held_udid is not None:
                await self.clear_location(self.held_udid, deadline_ms)
        finally:
            await self.close_session()

    async def dispatch(self, request, deadline_ms):
        command = request.get("cmd")
        if command == "ping":
            return {"pong": True}
        if command == "devices":
            return await list_iphones()
        if command not in ("status", "mount", "reveal_developer_mode", "set_location", "clear_location"):
            raise EngineError("unknown_command", "This command is not supported.")
        udid = request.get("udid")
        if not isinstance(udid, str) or not udid.strip():
            raise EngineError("invalid_request", "Provide a valid iPhone identifier.")

        if command == "set_location":
            await self.set_location(
                udid, coordinate(request, "lat", 90), coordinate(request, "lon", 180), deadline_ms,
            )
            return {}
        if command == "clear_location":
            await self.clear_location(udid, deadline_ms)
            return {}

        async with AsyncExitStack() as stack:
            client = await stack.enter_async_context(usb_iphone(udid))
            if command == "status":
                return await status(client)
            if command == "reveal_developer_mode":
                if not client.paired:
                    raise exc.NotPairedError()
                seconds_left(deadline_ms)
                await AmfiService(client).reveal_developer_mode_option_in_ui()
                return {}
            await require_developer_access(client)
            provider = await developer_provider(stack, client)
            request_id = request["id"]
            reporting = True

            def progress(fraction):
                if reporting and deadline_ms > time.time_ns() // 1_000_000:
                    self.emit({"event": "progress", "id": request_id, "fraction": fraction})

            try:
                await mount_image(provider, self.mount_worker, deadline_ms, progress)
            except exc.AlreadyMountedError:
                progress(1.0)
            finally:
                reporting = False
            return {"ddi_mounted": True}


def error_response(request_id, error):
    return {"id": request_id, "ok": False, "error": {"code": error.code, "message": str(error)}}


async def serve(input_fd, output_fd):
    loop = asyncio.get_running_loop()
    stopped = asyncio.Event()
    pending = asyncio.Queue(maxsize=MAX_PENDING)
    input_buffer = bytearray()
    outgoing = deque()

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

    def emit(message):
        if stopped.is_set():
            return
        if len(outgoing) >= MAX_PENDING * 2:
            stopped.set()
            return
        outgoing.append(json.dumps(message, allow_nan=False).encode() + b"\n")
        flush()

    def receive():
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
            try:
                pending.put_nowait(request)
            except asyncio.QueueFull:
                emit(error_response(request["id"], EngineError("timed_out", "Parrot is busy. Try again in a moment.")))
        if len(input_buffer) > MAX_REQUEST_BYTES:
            stopped.set()

    engine = Engine(emit)

    async def process_requests():
        while not stopped.is_set():
            request = await pending.get()
            request_id = request["id"]
            command = request.get("cmd")
            deadline_ms = request.get("deadline_ms")
            try:
                if type(deadline_ms) is not int or not -(2**63) <= deadline_ms < 2**63:
                    raise EngineError("invalid_request", "Provide a valid request deadline.")
                async with asyncio.timeout(seconds_left(deadline_ms)):
                    data = await engine.dispatch(request, deadline_ms)
                emit({"id": request_id, "ok": True, "data": data})
            except Exception as error:
                if not isinstance(error, (EngineError, TimeoutError)):
                    LOG.warning("%s failed: %s: %s", command, type(error).__name__, error)
                emit(error_response(request_id, friendly_error(error, command)))

    os.set_blocking(input_fd, False)
    os.set_blocking(output_fd, False)
    loop.add_reader(input_fd, receive)
    worker = asyncio.create_task(process_requests())
    try:
        await stopped.wait()
    finally:
        stopped.set()
        loop.remove_reader(input_fd)
        loop.remove_writer(output_fd)
        # Cancellation prevents queued work and in-flight host preparation from reaching the phone.
        worker.cancel()
        deadline_ms = time.time_ns() // 1_000_000 + 5000
        try:
            async with asyncio.timeout(5):
                await asyncio.wait({worker})
                await engine.shutdown(deadline_ms)
        except Exception as error:
            LOG.warning("Could not clear the location on exit: %s", error)


if __name__ == "__main__":
    logging.basicConfig(level=logging.WARNING, stream=sys.stderr)
    input_fd = sys.stdin.fileno()
    output_fd = sys.stdout.fileno()
    with redirect_stdout(sys.stderr):
        asyncio.run(serve(input_fd, output_fd))
