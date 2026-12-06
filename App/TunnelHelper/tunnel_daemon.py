"""Maintain leased USB tunnels and publish snapshots on a local socket."""

import asyncio
from contextlib import AsyncExitStack, closing, suppress
import ctypes
import fcntl
import ipaddress
import json
import logging
from logging.handlers import RotatingFileHandler
import os
from pathlib import Path
import signal
import socket
import stat
import struct
import sys

LOG = logging.getLogger("parrot.tunnel")
MAX_LISTING_BYTES = 64 * 1024
MAX_CONNECTIONS = 8
CONNECTION_TIMEOUT = 0.75
LEASE_SECONDS = 60
TEARDOWN_TIMEOUT = 10
_detached_tasks = set()
IPV6_BOUND_IF = 125  # Darwin netinet6/in6.h
_getpeereid = ctypes.CDLL(None, use_errno=True).getpeereid
_getpeereid.argtypes = (ctypes.c_int, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint32))
_getpeereid.restype = ctypes.c_int


def peer_uid(peer):
    uid, gid = ctypes.c_uint32(), ctypes.c_uint32()
    if _getpeereid(peer.fileno(), ctypes.byref(uid), ctypes.byref(gid)) != 0:
        raise OSError(ctypes.get_errno(), "Could not read Unix socket credentials")
    return uid.value


class TunnelState:
    def __init__(self, lease_seconds=LEASE_SECONDS):
        self.endpoints = {}
        self.snapshot = b"{}\n"
        self.renewed = asyncio.Event()
        self.deadline = 0
        self.lease_seconds = lease_seconds
        self.generation = 0

    def renew(self):
        now = asyncio.get_running_loop().time()
        if now >= self.deadline:
            self.expire()
        self.deadline = now + self.lease_seconds
        self.renewed.set()

    def expire(self):
        self.generation += 1
        self.endpoints.clear()
        self.snapshot = b"{}\n"

    def lease_publisher(self):
        generation = self.generation

        def publish(udid, endpoint):
            if self.generation == generation:
                self.publish(udid, endpoint)

        return publish

    def publish(self, udid, endpoint):
        if endpoint is None:
            if self.endpoints.pop(udid, None) is None:
                return
        else:
            self.endpoints[udid] = endpoint
        payload = json.dumps(self.endpoints, separators=(",", ":")).encode() + b"\n"
        self.snapshot = payload if len(payload) <= MAX_LISTING_BYTES else b""


async def reply_to_peer(peer, allowed_uid, state):
    loop = asyncio.get_running_loop()
    with closing(peer), suppress(OSError, TimeoutError):
        if peer_uid(peer) != allowed_uid:
            return
        peer.setblocking(False)
        async with asyncio.timeout(CONNECTION_TIMEOUT):
            request = await loop.sock_recv(peer, 1)
            if request == b"L":
                state.renew()
            elif request != b"S":
                return
            await loop.sock_sendall(peer, state.snapshot)


async def accept_connections(listener, allowed_uid, state):
    loop = asyncio.get_running_loop()
    slots = asyncio.Semaphore(MAX_CONNECTIONS)

    def release_connection(task, peer):
        if task.cancelled():
            peer.close()  # The task may have been cancelled before it started.
        slots.release()

    async with asyncio.TaskGroup() as clients:
        while True:
            await slots.acquire()
            try:
                peer, _ = await loop.sock_accept(listener)
            except OSError:
                slots.release()
                # Resource exhaustion and transient accept errors are local to the
                # listener. Back off without interrupting USB work or lease expiry.
                await asyncio.sleep(0.25)
                continue
            task = clients.create_task(reply_to_peer(peer, allowed_uid, state))
            task.add_done_callback(lambda task, peer=peer: release_connection(task, peer))


async def serve(socket_path, allowed_uid, state):
    # The installer grants the configured user search access through a named
    # ACL. Its root ownership keeps users from replacing the socket or lock.
    directory = socket_path.parent.lstat()
    if not stat.S_ISDIR(directory.st_mode) or directory.st_uid != 0 or stat.S_IMODE(directory.st_mode) != 0o700:
        raise PermissionError("Unsafe tunnel socket directory")
    lock = os.open(socket_path.with_suffix(".lock"), os.O_CREAT | os.O_NOFOLLOW | os.O_RDONLY, 0o600)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        socket_path.unlink(missing_ok=True)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.setblocking(False)
            listener.bind(str(socket_path))
            try:
                socket_path.chmod(0o666)
                listener.listen(MAX_CONNECTIONS)
                await accept_connections(listener, allowed_uid, state)
            finally:
                socket_path.unlink(missing_ok=True)
    finally:
        os.close(lock)


def library():
    # Keep the listing protocol testable without importing USB or tunnel code.
    from pymobiledevice3.remote.tunnel_service import CoreDeviceTunnelProxy
    from pymobiledevice3.lockdown import DeviceClass, create_using_usbmux
    from pymobiledevice3.usbmux import select_devices_by_connection_type
    return CoreDeviceTunnelProxy, DeviceClass, create_using_usbmux, select_devices_by_connection_type


def usb_interface_names(udid):
    from ioregistry.exceptions import IORegistryException
    from ioregistry.ioentry import get_io_services_by_type

    normalized = udid.replace("-", "").casefold()
    for entry in get_io_services_by_type("IOEthernetInterface"):
        try:
            device = entry.get_parent_by_type("IOService", "IOUSBHostDevice").properties
            name = entry.properties.get("BSD Name")
        except IORegistryException:
            continue
        serial = device.get("USB Serial Number")
        if isinstance(name, str) and isinstance(serial, str) and serial.replace("-", "").casefold() == normalized:
            yield name


async def browse_usb_rsd(scope):
    """Resolve legacy RSD using only packets on one physical USB interface."""
    from pymobiledevice3.bonjour import (
        MDNS_MCAST_V6, MDNS_PORT, QTYPE_PTR, REMOTED_SERVICE_NAME, build_query, parse_mdns_message,
    )

    loop = asyncio.get_running_loop()
    query = build_query(REMOTED_SERVICE_NAME, QTYPE_PTR, unicast=True)
    addresses = set()
    try:
        index = socket.if_nametoindex(scope)
        with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as sock:
            # Darwin's IPV6_BOUND_IF restricts receives as well as sends. An
            # ephemeral source port asks for a unicast mDNS reply on this socket.
            sock.setsockopt(socket.IPPROTO_IPV6, IPV6_BOUND_IF, index)
            sock.setblocking(False)
            sock.bind(("::", 0))
            await loop.sock_sendto(sock, query, (MDNS_MCAST_V6, MDNS_PORT, 0, index))
            async with asyncio.timeout(1.5):
                for _ in range(64):
                    data, (host, port, _, _) = await loop.sock_recvfrom(sock, 4096)
                    if port != MDNS_PORT or not ipaddress.IPv6Address(host).is_link_local:
                        continue
                    try:
                        records = parse_mdns_message(data)
                    except (ValueError, IndexError, struct.error):
                        continue
                    if any(record.get("type") == QTYPE_PTR and record.get("name") == REMOTED_SERVICE_NAME
                           for record in records):
                        addresses.add(f"{host.partition('%')[0]}%{scope}")
    except (OSError, TimeoutError):
        pass
    return addresses


async def open_legacy_tunnel(stack, udid, establishment_lock):
    # iOS 17.0–17.3 uses QUIC on the physical USB network interface. Pass only
    # a link-local peer on the interface associated with this phone's USB serial.
    from pymobiledevice3.exceptions import ConnectionTerminatedError, StreamClosedError
    from pymobiledevice3.osu.os_utils import get_os_utils
    from pymobiledevice3.remote.remote_service_discovery import RSD_PORT, RemoteServiceDiscoveryService
    from pymobiledevice3.remote.remotexpc import remoted_handshake_uuid
    from pymobiledevice3.remote.tunnel_service import create_core_device_tunnel_service_using_rsd
    from pymobiledevice3.remote.utils import stop_remoted

    addresses = get_os_utils().usb_rsd_addresses()
    if addresses is None:
        scopes = set(usb_interface_names(udid))
        candidates = set().union(*await asyncio.gather(*(browse_usb_rsd(scope) for scope in scopes)))
    else:
        candidates = {address for serial, address in addresses.items() if serial.casefold() == udid}

    for address in candidates:
        host, _, scope = address.partition("%")
        try:
            if not scope or not ipaddress.IPv6Address(host).is_link_local:
                continue
        except ValueError:
            continue
        async with establishment_lock, AsyncExitStack() as attempt:
            rsd = RemoteServiceDiscoveryService(
                (address, RSD_PORT), handshake_uuid=await asyncio.to_thread(remoted_handshake_uuid),
            )
            attempt.push_async_callback(rsd.close)
            # The upstream library requires remoted to yield its USB link while
            # opening RSD. Release it before publishing the tunnel.
            with stop_remoted():
                try:
                    await asyncio.wait_for(rsd.connect(), timeout=3)
                except (OSError, TimeoutError, EOFError, ConnectionTerminatedError, StreamClosedError):
                    continue
                if (rsd.udid or "").casefold() != udid:
                    continue
                service = await create_core_device_tunnel_service_using_rsd(rsd)
                attempt.push_async_callback(service.close)
                tunnel = await attempt.enter_async_context(service.start_quic_tunnel())
            stack.push_async_callback(attempt.pop_all().aclose)
            return tunnel
    return None


async def open_usb_tunnel(stack, device, establishment_lock, api):
    from packaging.version import Version

    proxy, device_class, connect, _ = api
    udid = device.serial.casefold()
    async with await connect(serial=device.serial, connection_type="USB", autopair=False) as phone:
        if (not phone.paired or phone.device_class != device_class.IPHONE
                or phone.identifier.casefold() != udid or phone.service.mux_device.devid != device.devid):
            return None
        version = Version(phone.product_version)
        if version >= Version("17.4"):
            service = await proxy.create(phone)
            stack.push_async_callback(service.close)
    if version >= Version("17.4"):
        return await stack.enter_async_context(service.start_tcp_tunnel())
    if version >= Version("17"):
        return await open_legacy_tunnel(stack, udid, establishment_lock)
    return None


def cancel_detached(task):
    def finished(task):
        _detached_tasks.discard(task)
        if not task.cancelled() and (error := task.exception()) is not None:
            LOG.debug("USB tunnel cleanup failed (%s)", type(error).__name__)

    _detached_tasks.add(task)
    task.add_done_callback(finished)
    task.cancel()


def abort_tunnel(client):
    # The pinned pymobiledevice3 uses a service stream for USB TCP, a qh3
    # datagram transport for legacy QUIC, and a synchronous Darwin utun.
    stream = getattr(getattr(client, "_service", None), "writer", None)
    transport = stream.transport if stream is not None else getattr(client, "_transport", None)
    if transport is not None:
        with suppress(Exception):
            transport.abort()
    for name in ("_timer", "_transmit_task", "_keep_alive_task", "_sock_read_task", "_tun_read_task"):
        handle = getattr(client, name, None)
        if handle is not None:
            handle.cancel()
    quic_closed = getattr(client, "_closed", None)
    if quic_closed is not None:
        quic_closed.set()
    if client.tun is not None:
        tun, client.tun = client.tun, None
        with suppress(OSError, ValueError):
            asyncio.get_running_loop().remove_reader(tun.fileno())
        tun.close()


async def close_tunnel(stack, tunnel):
    cleanup = asyncio.create_task(stack.aclose())
    closed = False
    try:
        done, _ = await asyncio.wait((cleanup,), timeout=TEARDOWN_TIMEOUT)
        if done:
            cleanup.result()
            closed = True
        else:
            LOG.warning("USB tunnel teardown timed out")
    except Exception as error:
        LOG.debug("USB tunnel teardown failed (%s)", type(error).__name__)
    finally:
        if not cleanup.done():
            cancel_detached(cleanup)
        if not closed and tunnel is not None:
            try:
                abort_tunnel(tunnel.client)
            except Exception as error:
                LOG.warning("Could not force-close a USB tunnel (%s)", type(error).__name__)


async def maintain_tunnel(device, publish, establishment_lock, api):
    udid = device.serial.casefold()
    stack = AsyncExitStack()
    tunnel = disconnected = None
    try:
        async with asyncio.timeout(10):
            tunnel = await open_usb_tunnel(stack, device, establishment_lock, api)
        if tunnel is None or asyncio.current_task().cancelling():
            return
        address = ipaddress.IPv6Address(tunnel.address)
        if address.is_unspecified or address.is_multicast or address.is_loopback:
            raise ValueError("Invalid tunnel address")
        if type(tunnel.port) is not int or not 0 < tunnel.port < 65536:
            raise ValueError("Invalid tunnel port")
        publish(udid, {"tunnel-address": str(address), "tunnel-port": tunnel.port})
        LOG.info("Opened a USB tunnel")
        # Cancelling this wait must not wait for cancellation of the upstream
        # socket reader before we can start tearing down the transport.
        disconnected = asyncio.create_task(tunnel.client.wait_closed())
        await asyncio.wait((disconnected,))
        disconnected.result()
    except Exception as error:
        LOG.debug("USB tunnel unavailable (%s)", type(error).__name__)
    finally:
        publish(udid, None)
        try:
            await close_tunnel(stack, tunnel)
        finally:
            if disconnected is not None:
                cancel_detached(disconnected)
        if tunnel is not None:
            LOG.info("Closed a USB tunnel")


async def monitor(publish, api):
    _, _, _, scan = api
    tasks = {}
    legacy_establishment_lock = asyncio.Lock()
    try:
        while True:
            try:
                async with asyncio.timeout(3):
                    devices = {device.serial.casefold(): device for device in await scan("USB")}
            except Exception as error:
                LOG.debug("USB scan unavailable (%s)", type(error).__name__)
            else:
                for udid, (device_id, task) in list(tasks.items()):
                    if udid not in devices or devices[udid].devid != device_id:
                        publish(udid, None)
                        if not task.cancelling():
                            task.cancel()
                    if task.done():
                        tasks.pop(udid)
                for udid, device in devices.items():
                    if udid not in tasks:
                        tasks[udid] = (
                            device.devid, asyncio.create_task(
                                maintain_tunnel(device, publish, legacy_establishment_lock, api),
                            ),
                        )
            await asyncio.sleep(2)
    finally:
        active = [task for _, task in tasks.values()]
        for task in active:
            if not task.cancelling():
                task.cancel()
        await asyncio.gather(*active, return_exceptions=True)


async def monitor_leases(state, api):
    loop = asyncio.get_running_loop()
    cancellation = None
    async with asyncio.TaskGroup() as tasks:
        try:
            while True:
                await state.renewed.wait()
                generation = state.generation
                monitor_task = tasks.create_task(monitor(state.lease_publisher(), api))
                try:
                    while generation == state.generation:
                        state.renewed.clear()
                        if loop.time() >= state.deadline:
                            break
                        try:
                            async with asyncio.timeout_at(state.deadline):
                                await state.renewed.wait()
                        except TimeoutError:
                            # A renewal can arrive in the same tick as the timeout.
                            pass
                finally:
                    if generation == state.generation:
                        state.expire()
                    monitor_task.cancel()
        except asyncio.CancelledError as error:
            # Let the group join monitors already tearing down without cancelling them again.
            cancellation = error
    if cancellation is not None:
        raise cancellation


async def run(socket_path, allowed_uid, api):
    stopping = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, stopping.set)
    state = TunnelState()
    async with asyncio.TaskGroup() as tasks:
        monitor_task = tasks.create_task(monitor_leases(state, api))
        listener_task = tasks.create_task(serve(socket_path, allowed_uid, state))
        await stopping.wait()
        monitor_task.cancel()
        listener_task.cancel()


def check_runtime(paths_only=False):
    import sysconfig

    runtime = Path(__file__).resolve().parent
    base = runtime / "python"
    venv = runtime / "venv"
    if (sys.version_info[:3] != (3, 14, 10) or Path(sys.base_prefix).resolve() != base
            or Path(sys.prefix).resolve() != venv or Path(sys.executable).resolve() != venv / "bin/python3.14"
            or Path(sysconfig.get_path("stdlib")).resolve() != base / "lib/python3.14"
            or Path(sysconfig.get_path("purelib")).resolve() != venv / "lib/python3.14/site-packages"
            or any(not path or not Path(path).resolve().is_relative_to(runtime) for path in sys.path)):
        raise RuntimeError("Unexpected Python interpreter or import paths")
    if not paths_only:
        from importlib.metadata import version

        if version("pymobiledevice3") != "11.69.1":
            raise RuntimeError("Unexpected pymobiledevice3 version")
        library()


def check_log_paths(log_path):
    for path in (Path(log_path), Path(log_path + ".1"), Path(log_path + ".2")):
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022 or info.st_nlink != 1:
            raise PermissionError("Unsafe Parrot log file")


class LogFormatter(logging.Formatter):
    def format(self, record):
        return super().format(record)[:4096]


def main():
    if sys.argv[1:] in (["--check"], ["--check-paths"]):
        check_runtime(paths_only=sys.argv[1] == "--check-paths")
        return
    socket_path, log_path, uid = sys.argv[1:]
    if os.geteuid() != 0 or not 0 < int(uid) < 2**32 - 1:
        raise PermissionError("Expected root and a valid installing UID")
    os.umask(0o077)
    check_log_paths(log_path)
    handler = RotatingFileHandler(log_path, maxBytes=1024 * 1024, backupCount=2, encoding="utf-8")
    handler.setFormatter(LogFormatter("%(asctime)s %(levelname)s %(name)s: %(message)s"))
    logging.basicConfig(handlers=[handler], level=logging.INFO)
    try:
        asyncio.run(run(Path(socket_path), int(uid), library()))
    except Exception:
        LOG.exception("The connection service exited")
        raise SystemExit(1) from None


if __name__ == "__main__":
    main()
