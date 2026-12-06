import asyncio
import json
import os
from pathlib import Path
import plistlib
import re
import socket
import stat
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, patch

import tunnel_daemon as daemon

HERE = Path(__file__).resolve().parent
WORKTREE = HERE.parents[1]


class FakeInstallerTests(unittest.TestCase):
    def setUp(self):
        scratch = WORKTREE / ".codex-temp"
        scratch.mkdir(exist_ok=True)
        temporary = tempfile.TemporaryDirectory(prefix="parrot-install-", dir=scratch)
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name) / "fake & root"
        self.root.mkdir()
        self.support = self.root / "Library/Application Support/Parrot"
        self.lock = self.support / ".install.lock"
        self.socket_dir = self.support / "run" / str(os.getuid())
        self.plist = self.root / "Library/LaunchDaemons/app.parrot.tunneld.plist"
        self.logs = self.root / "Library/Logs/Parrot"
        self.service_calls = self.root / "service-calls"
        self.running = self.root / "running-service"
        self.service_command = self.root / "fake-service-control"
        self.service_command.write_text('''#!/bin/sh
set -eu
running="$PARROT_INSTALL_ROOT/running-service"
stopping="$PARROT_INSTALL_ROOT/stopping-service"
lock="$PARROT_INSTALL_ROOT/Library/Application Support/Parrot/.install.lock"
printf '%s\\n' "$1" >> "$PARROT_INSTALL_ROOT/service-calls"
if /usr/bin/lockf -kn -t 0 "$lock" /usr/bin/true; then
    exit 5
else
    [ "$?" = 75 ] || exit 5
fi
case "$1" in
    print)
        [ -f "$running" ] || exit 113
        if [ -f "$stopping" ]; then
            [ "${FAIL_STOP_CONFIRMATION:-}" != 1 ] || exit 5
            [ -f "$PARROT_INSTALL_ROOT/Library/LaunchDaemons/app.parrot.tunneld.plist" ]
            [ -e "$PARROT_INSTALL_ROOT/Library/Application Support/Parrot/runtime" ]
            [ -d "$PARROT_INSTALL_ROOT/Library/Logs/Parrot" ]
            remaining=$(/bin/cat "$stopping")
            if [ "$remaining" = 0 ]; then
                /bin/rm "$stopping" "$running"
                exit 113
            fi
            printf '%s\\n' "$((remaining - 1))" > "$stopping"
        fi
        ;;
    bootout)
        [ "${FAIL_BOOTOUT:-}" != 1 ] || exit 5
        if [ -n "${STOP_DELAY:-}" ]; then
            printf '%s\\n' "$STOP_DELAY" > "$stopping"
        else
            /bin/rm "$running"
        fi
        ;;
    enable) ;;
    bootstrap)
        program=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$3")
        if [ "${PREVIOUS_PROGRAM:-}" = "$program" ] && [ ! -f "$PARROT_INSTALL_ROOT/restore-attempt" ]; then
            /usr/bin/touch "$PARROT_INSTALL_ROOT/restore-attempt"
            exit 5
        fi
        printf '%s' "$program" > "$running"
        [ -z "${PREVIOUS_PROGRAM:-}" ] || [ "$program" = "$PREVIOUS_PROGRAM" ] || exit 5
        ;;
    *) exit 2 ;;
esac
''')
        self.service_command.chmod(0o700)

    def installer(self, action, *, check=True, **service_options):
        return subprocess.run(
            ["/bin/sh", HERE / "install-connection.sh", action, str(os.getuid())],
            env={"PARROT_INSTALL_ROOT": str(self.root), "PARROT_TEST_SERVICE_COMMAND": str(self.service_command),
                 **service_options}, check=check, capture_output=True, text=True, timeout=25,
        )

    def test_install_repair_and_uninstall(self):
        self.installer("install")
        inode = self.lock.stat().st_ino
        first = (self.support / "runtime").resolve()
        self.assertTrue(first.is_dir())
        manifest = plistlib.loads(self.plist.read_bytes())
        self.assertEqual(manifest["Label"], "app.parrot.tunneld")
        self.assertEqual(manifest["ProgramArguments"], [
            str(first / "venv/bin/python3.14"), "-I", "-B", str(first / "tunnel_daemon.py"),
            str(self.socket_dir / "tunnels.sock"), str(self.logs / "tunneld.log"), str(os.getuid()),
        ])
        self.assertEqual(manifest["EnvironmentVariables"]["HOME"], str(self.support / "state"))
        self.assertEqual(manifest["UserName"], "root")
        self.assertEqual(manifest["GroupName"], "wheel")
        self.assertIs(manifest["KeepAlive"], True)
        self.assertIs(manifest["RunAtLoad"], True)
        self.assertGreaterEqual(manifest["ThrottleInterval"], 10)
        self.assertEqual((first / "requirements.lock").read_bytes(), (HERE / "requirements.lock").read_bytes())
        for path, mode in [
            (self.support, 0o755), (self.support / "run", 0o755),
            (self.socket_dir, 0o700), (self.lock, 0o600),
            (self.support / "state", 0o700), (self.logs, 0o750), (self.plist, 0o644),
            (first, 0o755), (first / "python/bin/python3.14", 0o755),
            (first / "venv/bin/python3.14", 0o755), (first / "tunnel_daemon.py", 0o644),
        ]:
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), mode, path)
        self.assertEqual(self.socket_dir.stat().st_uid, os.getuid())
        access = subprocess.check_output(["/bin/ls", "-lde", self.socket_dir], text=True).splitlines()
        self.assertEqual(access[1:], [f" 0: user:{self.socket_dir.owner()} allow search"])
        log = self.logs / "tunneld.log"
        log.write_text("a log")
        legacy_socket = self.support / "run/tunnels.sock"
        legacy_socket.touch()
        self.installer("install")
        self.assertFalse(legacy_socket.exists())
        self.assertFalse(first.exists())
        self.assertEqual(len(list(self.support.glob("runtime.*"))), 1)
        self.assertEqual(log.read_text(), "a log")
        self.installer("uninstall")
        self.installer("uninstall")
        self.assertFalse(self.running.exists())
        self.assertFalse(self.plist.exists())
        self.assertEqual(list(self.support.iterdir()), [self.lock])
        self.assertEqual(self.lock.stat().st_ino, inode)
        self.assertFalse(self.logs.exists())
        self.assertEqual(list(self.plist.parent.iterdir()), [])
        self.installer("install")
        self.assertEqual(self.lock.stat().st_ino, inode)

    def test_install_and_uninstall_share_the_persistent_lock(self):
        self.installer("install")
        calls = self.service_calls.read_text()
        program = self.running.read_text()
        with subprocess.Popen(
            ["/usr/bin/lockf", "-k", self.lock, "/bin/sh", "-c", "echo ready; exec /bin/sleep 15"],
            stdout=subprocess.PIPE, text=True,
        ) as lock_holder:
            try:
                self.assertEqual(lock_holder.stdout.readline(), "ready\n")
                for action in ("install", "uninstall"):
                    result = self.installer(action, check=False)
                    self.assertEqual(result.returncode, 27, result.stderr)
                    self.assertIn("service change is in progress", result.stderr)
                    self.assertTrue(self.plist.exists())
                    self.assertEqual(self.service_calls.read_text(), calls)
                    self.assertEqual(self.running.read_text(), program)
            finally:
                lock_holder.terminate()
                lock_holder.wait(timeout=2)
        self.installer("uninstall")
        self.assertFalse(self.plist.exists())

    def test_uninstall_waits_for_stop_confirmation_before_removing_files(self):
        self.installer("install")
        self.service_calls.write_text("")
        result = self.installer("uninstall", check=False, STOP_DELAY="2", FAIL_STOP_CONFIRMATION="1")
        self.assertEqual(result.returncode, 26, result.stderr)
        self.assertTrue(self.running.exists())
        self.assertTrue(self.plist.is_file())
        self.assertTrue((self.support / "runtime").is_dir())
        self.assertTrue(self.logs.is_dir())

        self.service_calls.write_text("")
        self.installer("uninstall", STOP_DELAY="2")
        self.assertEqual(self.service_calls.read_text().splitlines(), ["print", "bootout", "print", "print", "print"])
        self.assertFalse(self.running.exists())
        self.assertFalse(self.plist.exists())

    def test_failed_repair_leaves_previous_generation_running(self):
        self.installer("install")
        program = self.running.read_text()
        manifest = self.plist.read_bytes()
        runtime = (self.support / "runtime").resolve()
        for failure in ({"FAIL_BOOTOUT": "1"}, {"PREVIOUS_PROGRAM": program}):
            with self.subTest(failure=failure):
                result = self.installer("install", check=False, **failure)
                self.assertEqual(result.returncode, 25, result.stderr)
                self.assertEqual(self.running.read_text(), program)
                self.assertEqual(self.plist.read_bytes(), manifest)
                self.assertEqual((self.support / "runtime").resolve(), runtime)
                self.assertEqual(list(self.support.glob("runtime.*")), [runtime])

    def test_installer_rejects_writable_or_symlinked_parent(self):
        library = self.root / "Library"
        library.mkdir()
        outside = self.root.parent / "untouched"
        outside.mkdir()
        link = library / "Application Support"
        link.symlink_to(outside, target_is_directory=True)
        result = self.installer("install", check=False)
        self.assertEqual(result.returncode, 21, result.stderr)
        self.assertEqual(list(outside.iterdir()), [])
        link.unlink()
        link.mkdir()
        link.chmod(0o777)
        result = self.installer("install", check=False)
        self.assertEqual(result.returncode, 21, result.stderr)
        self.assertFalse(self.plist.exists())

    def test_lock_contains_only_exact_pins_and_sha256_wheel_hashes(self):
        content = (HERE / "requirements.lock").read_text()
        pins = {}
        for line in content.replace("\\\n", "").splitlines():
            if not line or line.startswith("#"):
                continue
            pin, *hashes = line.split()
            self.assertRegex(pin, r"^[a-z0-9-]+==[0-9][a-z0-9.]+$")
            self.assertTrue(hashes, pin)
            self.assertTrue(all(re.fullmatch(r"--hash=sha256:[0-9a-f]{64}", item) for item in hashes), pin)
            name, _ = pin.split("==")
            self.assertNotIn(name, pins)
            pins[name] = (pin, hashes)
        self.assertGreaterEqual(len(pins), 90)
        self.assertEqual(pins["pymobiledevice3"][0], "pymobiledevice3==11.69.1")
        self.assertIn(
            "--hash=sha256:516616df6b39758353faf723110bc412d4e9386345c6a1a32529250eb3d21d47",
            pins["pymobiledevice3"][1],
        )


class SocketListingTests(unittest.IsolatedAsyncioTestCase):
    async def exchange(self, state, request, uid=os.geteuid()):
        server, client = socket.socketpair()
        with client:
            self.assertEqual(daemon.peer_uid(server), os.geteuid())
            client.setblocking(False)
            loop = asyncio.get_running_loop()
            if request:
                await loop.sock_sendall(client, request)
            await asyncio.wait_for(daemon.reply_to_peer(server, uid, state), timeout=1)
            try:
                return await asyncio.wait_for(loop.sock_recv(client, 1024), timeout=1)
            except ConnectionResetError:
                return b""

    async def test_snapshot_uses_cache_and_does_not_renew_lease(self):
        state = daemon.TunnelState()
        self.assertEqual(await self.exchange(state, b"S"), b"{}\n")
        state.publish("phone", {"tunnel-address": "fd00::7", "tunnel-port": 50001})
        with patch.object(daemon.json, "dumps", side_effect=AssertionError("the snapshot must be cached")):
            body = await self.exchange(state, b"S")
        self.assertEqual(json.loads(body), state.endpoints)
        self.assertFalse(state.renewed.is_set())

    async def test_only_authorized_lease_request_renews(self):
        state = daemon.TunnelState()
        self.assertEqual(await self.exchange(state, b"L", uid=0), b"")
        with patch.object(daemon, "peer_uid", side_effect=OSError):
            server, client = socket.socketpair()
            with client:
                await daemon.reply_to_peer(server, os.geteuid(), state)
                self.assertEqual(client.recv(1024), b"")
        self.assertEqual(await self.exchange(state, b"?"), b"")
        self.assertFalse(state.renewed.is_set())
        self.assertEqual(await self.exchange(state, b"L"), b"{}\n")
        self.assertTrue(state.renewed.is_set())

    async def test_idle_peer_is_disconnected_on_timeout(self):
        state = daemon.TunnelState()
        with patch.object(daemon, "CONNECTION_TIMEOUT", 0.02):
            self.assertEqual(await self.exchange(state, b""), b"")
        self.assertFalse(state.renewed.is_set())

    async def test_accept_error_recovers_and_connection_slots_are_bounded(self):
        state = daemon.TunnelState()
        server, client = socket.socketpair()
        loop = asyncio.get_running_loop()
        accepted, resumed = asyncio.Event(), asyncio.Event()
        attempts = 0

        async def accept(_):
            nonlocal attempts
            attempts += 1
            if attempts == 1:
                raise OSError("transient accept failure")
            if attempts == 2:
                accepted.set()
                return server, None
            resumed.set()
            await asyncio.Future()

        with client, patch.object(loop, "sock_accept", accept), patch.object(daemon, "MAX_CONNECTIONS", 1):
            task = asyncio.create_task(daemon.accept_connections(None, os.geteuid(), state))
            try:
                await asyncio.wait_for(accepted.wait(), timeout=1)
                self.assertEqual(attempts, 2)
                client.setblocking(False)
                await loop.sock_sendall(client, b"S")
                self.assertEqual(await asyncio.wait_for(loop.sock_recv(client, 1024), timeout=1), b"{}\n")
                await asyncio.wait_for(resumed.wait(), timeout=1)
            finally:
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)


class USBLifecycleTests(unittest.IsolatedAsyncioTestCase):
    async def test_untrusted_phone_never_creates_proxy(self):
        device = SimpleNamespace(serial="phone", devid=7)
        proxy = SimpleNamespace(create=AsyncMock())
        connection = AsyncMock()
        connection.__aenter__.return_value = SimpleNamespace(paired=False)
        connect = AsyncMock(return_value=connection)
        api = proxy, object(), connect, None
        async with daemon.AsyncExitStack() as stack:
            self.assertIsNone(await daemon.open_usb_tunnel(stack, device, asyncio.Lock(), api))
        connect.assert_awaited_once_with(serial="phone", connection_type="USB", autopair=False)
        proxy.create.assert_not_awaited()

    async def test_closed_tunnel_is_removed_from_snapshot(self):
        state = daemon.TunnelState()
        waiting = asyncio.Event()
        closed = asyncio.Event()

        async def wait_closed():
            waiting.set()
            await closed.wait()

        tunnel = SimpleNamespace(address="fd00::7", port=50001, client=SimpleNamespace(wait_closed=wait_closed))
        with patch.object(daemon, "open_usb_tunnel", AsyncMock(return_value=tunnel)):
            device = SimpleNamespace(serial="PHONE", devid=7)
            task = asyncio.create_task(daemon.maintain_tunnel(device, state.publish, asyncio.Lock(), None))
            await asyncio.wait_for(waiting.wait(), timeout=1)
            self.assertEqual(state.endpoints, {"phone": {"tunnel-address": "fd00::7", "tunnel-port": 50001}})
            closed.set()
            await asyncio.wait_for(task, timeout=1)
            self.assertEqual(state.snapshot, b"{}\n")

    async def test_lease_starts_usb_monitor_and_expiry_closes_tunnel(self):
        state = daemon.TunnelState(lease_seconds=0.15)
        loop = asyncio.get_running_loop()
        opened, closed = asyncio.Event(), asyncio.Event()
        scan = AsyncMock(return_value=[SimpleNamespace(serial="phone", devid=7)])

        async def wait_closed():
            opened.set()
            await asyncio.Future()

        async def open_tunnel(stack, *_):
            stack.callback(closed.set)
            return SimpleNamespace(address="fd00::7", port=50001, client=SimpleNamespace(wait_closed=wait_closed))

        with patch.object(daemon, "open_usb_tunnel", open_tunnel):
            task = asyncio.create_task(daemon.monitor_leases(state, (None, None, None, scan)))
            try:
                await asyncio.sleep(0)
                scan.assert_not_awaited()
                state.renew()
                first_deadline = state.deadline
                await asyncio.wait_for(opened.wait(), timeout=1)
                self.assertIn("phone", state.endpoints)
                state.lease_seconds = 60
                state.renew()
                await asyncio.sleep(max(0, first_deadline - loop.time()) + 0.03)
                self.assertFalse(closed.is_set())
                state.lease_seconds = 0.02
                state.renew()
                await asyncio.wait_for(closed.wait(), timeout=1)
                self.assertEqual(state.snapshot, b"{}\n")
                scan.assert_awaited_once_with("USB")
            finally:
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)

    async def test_expired_tunnel_force_closes_even_if_cleanup_ignores_cancellation(self):
        state = daemon.TunnelState(lease_seconds=0.03)
        device = SimpleNamespace(serial="phone", devid=7)
        scan = AsyncMock(return_value=[device])
        for transport_type in ("TCP", "QUIC"):
            with self.subTest(transport=transport_type):
                opened, forced, cancellation_seen = asyncio.Event(), asyncio.Event(), asyncio.Event()
                release, finished = asyncio.Event(), asyncio.Event()

                async def wait_closed():
                    opened.set()
                    try:
                        await forced.wait()
                    except asyncio.CancelledError:
                        await forced.wait()

                async def stalled_close():
                    try:
                        await asyncio.Future()
                    except asyncio.CancelledError:
                        cancellation_seen.set()
                        await release.wait()
                    finally:
                        finished.set()

                transport = SimpleNamespace(abort=Mock(side_effect=forced.set))
                tun = SimpleNamespace(fileno=lambda: -1, close=Mock())
                client = SimpleNamespace(wait_closed=wait_closed, tun=tun)
                if transport_type == "TCP":
                    client._service = SimpleNamespace(writer=SimpleNamespace(transport=transport))
                else:
                    client._transport = transport
                    client._closed = asyncio.Event()

                async def open_tunnel(stack, *_):
                    stack.push_async_callback(stalled_close)
                    return SimpleNamespace(address="fd00::7", port=50001, client=client)

                with (patch.object(daemon, "open_usb_tunnel", open_tunnel),
                      patch.object(daemon, "TEARDOWN_TIMEOUT", 0.03), self.assertLogs(daemon.LOG, "WARNING")):
                    task = asyncio.create_task(daemon.monitor_leases(state, (None, None, None, scan)))
                    try:
                        state.lease_seconds = 60
                        state.renew()
                        await asyncio.wait_for(opened.wait(), timeout=1)
                        state.lease_seconds = 0.02
                        state.renew()
                        await asyncio.wait_for(forced.wait(), timeout=1)
                        await asyncio.wait_for(cancellation_seen.wait(), timeout=1)
                        self.assertEqual(state.snapshot, b"{}\n")
                        self.assertIsNone(client.tun)
                        transport.abort.assert_called_once_with()
                        tun.close.assert_called_once_with()
                        if transport_type == "QUIC":
                            self.assertTrue(client._closed.is_set())
                        task.cancel()
                        retired, _ = await asyncio.wait((task,), timeout=1)
                        self.assertIn(task, retired)
                        self.assertFalse(finished.is_set())
                    finally:
                        release.set()
                        task.cancel()
                        await asyncio.gather(task, return_exceptions=True)
                    await asyncio.wait_for(finished.wait(), timeout=1)

    async def test_renewed_lease_opens_a_fresh_tunnel_while_old_teardown_waits(self):
        state = daemon.TunnelState()
        scan = AsyncMock(return_value=[SimpleNamespace(serial="phone", devid=7)])
        opened, reopened = asyncio.Event(), asyncio.Event()
        closing, release, closed = asyncio.Event(), asyncio.Event(), asyncio.Event()

        async def stalled_close():
            closing.set()
            await release.wait()
            closed.set()

        async def open_tunnel(stack, *_):
            if not opened.is_set():
                stack.push_async_callback(stalled_close)
                signal, port = opened, 50001
            else:
                signal, port = reopened, 50002

            async def wait_closed():
                signal.set()
                await asyncio.Future()

            return SimpleNamespace(address="fd00::7", port=port, client=SimpleNamespace(wait_closed=wait_closed))

        with patch.object(daemon, "open_usb_tunnel", open_tunnel):
            task = asyncio.create_task(daemon.monitor_leases(state, (None, None, None, scan)))
            try:
                state.renew()
                await asyncio.wait_for(opened.wait(), timeout=1)
                state.lease_seconds = 0.02
                state.renew()
                await asyncio.wait_for(closing.wait(), timeout=1)
                self.assertEqual(state.snapshot, b"{}\n")
                state.lease_seconds = 60
                state.renew()
                await asyncio.wait_for(reopened.wait(), timeout=1)
                self.assertFalse(closed.is_set())
                self.assertEqual(state.endpoints["phone"]["tunnel-port"], 50002)
                release.set()
                await asyncio.wait_for(closed.wait(), timeout=1)
                self.assertEqual(state.endpoints["phone"]["tunnel-port"], 50002)
            finally:
                release.set()
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)
