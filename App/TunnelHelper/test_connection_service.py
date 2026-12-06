import asyncio
from contextlib import asynccontextmanager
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
print_failed="$PARROT_INSTALL_ROOT/stop-print-failed"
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
            if [ "${FAIL_FIRST_STOP_CONFIRMATION:-}" = 1 ] && [ ! -f "$print_failed" ]; then
                /usr/bin/touch "$print_failed"
                exit 5
            fi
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
        if [ "${RESTORE_NOT_RUNNING:-}" = 1 ] && [ -f "$print_failed" ] && [ ! -f "$stopping" ]; then
            printf 'state = waiting\\n'
        else
            printf 'state = running\\n'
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
        [ ! -f "$stopping" ] || exit 5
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

    def test_failed_stop_confirmation_waits_for_unload_then_restores_previous_job(self):
        self.installer("install")
        program = self.running.read_text()
        manifest = self.plist.read_bytes()
        runtime = (self.support / "runtime").resolve()
        self.service_calls.write_text("")

        result = self.installer("install", check=False, STOP_DELAY="2", FAIL_FIRST_STOP_CONFIRMATION="1")

        self.assertEqual(result.returncode, 25, result.stderr)
        self.assertEqual(self.running.read_text(), program)
        self.assertEqual(self.plist.read_bytes(), manifest)
        self.assertEqual(list(self.support.glob("runtime.*")), [runtime])
        self.assertEqual(self.service_calls.read_text().splitlines(), [
            "print", "bootout", "print", "print", "print", "print", "print", "enable", "bootstrap", "print",
        ])

    def test_failed_repair_reports_rollback_failure_when_restored_job_never_runs(self):
        self.installer("install")
        result = self.installer(
            "install", check=False, STOP_DELAY="0", FAIL_FIRST_STOP_CONFIRMATION="1", RESTORE_NOT_RUNNING="1",
        )
        self.assertEqual(result.returncode, 28, result.stderr)
        self.assertIn("could not restore the previous connection service", result.stderr)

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

    async def test_snapshot_withdraws_expired_endpoints_before_monitor_runs(self):
        state = daemon.TunnelState()
        state.renew()
        state.publish("phone", {"tunnel-address": "fd00::7", "tunnel-port": 50001})
        state.deadline = asyncio.get_running_loop().time() - 1
        self.assertEqual(await self.exchange(state, b"S"), b"{}\n")
        self.assertFalse(state.renewed.is_set())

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
        connection.__aenter__.return_value = SimpleNamespace(paired=False, service=None)
        connect = AsyncMock(return_value=connection)
        api = proxy, object(), connect, None
        async with daemon.TunnelResources() as stack:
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

        tunnel = SimpleNamespace(wait_closed=wait_closed), "fd00::7", 50001
        with patch.object(daemon, "open_usb_tunnel", AsyncMock(return_value=tunnel)):
            device = SimpleNamespace(serial="PHONE", devid=7)
            registry = daemon.DeviceRegistry()
            registry.reconcile(0, {"phone": device}, state.publish, None)
            task = registry.devices["phone"].task
            try:
                await asyncio.wait_for(waiting.wait(), timeout=1)
                self.assertEqual(state.endpoints, {"phone": {"tunnel-address": "fd00::7", "tunnel-port": 50001}})
                closed.set()
                await asyncio.wait_for(task, timeout=1)
                self.assertEqual(state.snapshot, b"{}\n")
            finally:
                await registry.stop_generation(0)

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
            return SimpleNamespace(wait_closed=wait_closed), "fd00::7", 50001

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
                    await asyncio.Future()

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
                    stack.track_abort(daemon.abort_client, client)
                    return client, "fd00::7", 50001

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

    async def test_renewal_scans_but_waits_for_the_previous_transport_to_close(self):
        state = daemon.TunnelState()
        opened, rescanned, reopened = asyncio.Event(), asyncio.Event(), asyncio.Event()
        closing, release, closed = asyncio.Event(), asyncio.Event(), asyncio.Event()
        active_transports = 0

        async def scan(_):
            if closing.is_set():
                rescanned.set()
                return [SimpleNamespace(serial="PHONE", devid=8)]
            return [SimpleNamespace(serial="Ph-One", devid=7)]

        async def open_tunnel(stack, *_):
            nonlocal active_transports
            self.assertEqual(active_transports, 0)
            active_transports += 1
            signal, port = (reopened, 50002) if opened.is_set() else (opened, 50001)

            async def close():
                nonlocal active_transports
                if signal is opened:
                    closing.set()
                    await release.wait()
                    closed.set()
                active_transports -= 1

            async def wait_closed():
                signal.set()
                await asyncio.Future()

            stack.push_async_callback(close)
            return SimpleNamespace(wait_closed=wait_closed), "fd00::7", port

        with (patch.object(daemon, "open_usb_tunnel", open_tunnel), patch.object(daemon, "SCAN_INTERVAL", 0.01)):
            task = asyncio.create_task(daemon.monitor_leases(state, (None, None, None, scan)))
            try:
                state.renew()
                await asyncio.wait_for(opened.wait(), timeout=1)
                self.assertEqual(state.endpoints["ph-one"]["tunnel-port"], 50001)
                state.lease_seconds = 0.02
                state.renew()
                await asyncio.wait_for(closing.wait(), timeout=1)
                self.assertEqual(state.snapshot, b"{}\n")
                state.lease_seconds = 60
                state.renew()
                await asyncio.wait_for(rescanned.wait(), timeout=1)
                self.assertFalse(reopened.is_set())
                self.assertEqual(active_transports, 1)

                release.set()
                await asyncio.wait_for(reopened.wait(), timeout=1)
                self.assertTrue(closed.is_set())
                self.assertEqual(active_transports, 1)
                self.assertEqual(state.endpoints["phone"]["tunnel-port"], 50002)
            finally:
                release.set()
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)
            self.assertEqual(active_transports, 0)

    async def test_tcp_aborts_proxy_stream_when_establishment_is_interrupted(self):
        registry = daemon.DeviceRegistry()
        device = SimpleNamespace(serial="PHONE", devid=7)
        establishing, forced, release = asyncio.Event(), asyncio.Event(), asyncio.Event()
        transport = SimpleNamespace(abort=Mock(side_effect=forced.set))
        service = SimpleNamespace(writer=SimpleNamespace(transport=transport))
        phone_connection = AsyncMock()
        phone_connection.__aenter__.return_value = SimpleNamespace(
            paired=True, device_class="iPhone", identifier="phone", product_version="17.4",
            service=SimpleNamespace(mux_device=SimpleNamespace(devid=7)),
        )

        @asynccontextmanager
        async def stalled_establishment(client, _):
            self.assertIs(client._service, service)
            establishing.set()
            # Simulate an upstream context stuck unwinding before it can yield a tunnel.
            while not release.is_set():
                try:
                    await release.wait()
                except asyncio.CancelledError:
                    continue
            raise asyncio.CancelledError
            yield

        proxy = SimpleNamespace(create=AsyncMock(return_value=SimpleNamespace(
            _service=service, close=AsyncMock(), _established=stalled_establishment,
        )))
        api = proxy, SimpleNamespace(IPHONE="iPhone"), AsyncMock(return_value=phone_connection), None
        publish = Mock()
        with patch.object(daemon, "TEARDOWN_TIMEOUT", 0.03), self.assertLogs(daemon.LOG, "WARNING"):
            registry.reconcile(0, {"phone": device}, publish, api)
            entry = registry.devices["phone"]
            try:
                await asyncio.wait_for(establishing.wait(), timeout=1)
                await asyncio.wait_for(registry.stop_generation(0), timeout=1)
                self.assertTrue(forced.is_set())
                transport.abort.assert_called_once_with()
                self.assertFalse(entry.worker.done())
                self.assertTrue(all(endpoint is None for _, endpoint in (call.args for call in publish.call_args_list)))
            finally:
                release.set()
                await asyncio.gather(entry.worker, return_exceptions=True)
            self.assertEqual(registry.devices, {})

    async def test_release_frees_the_slot_after_failed_close_and_abort(self):
        registry = daemon.DeviceRegistry()
        entry = SimpleNamespace(
            worker=asyncio.get_running_loop().create_future(), task=asyncio.get_running_loop().create_future(),
            closed=False, force_closed=False,
        )
        registry.devices["phone"] = entry
        registry.logged_capacity = True
        # maintain() has not finished its abort attempt yet.
        entry.worker.set_result(None)
        registry.release("phone", entry)
        self.assertIn("phone", registry.devices)
        # aclose() raised (closed stays False) and abort() returned False.
        entry.task.set_result(None)
        registry.release("phone", entry)
        self.assertEqual(registry.devices, {})
        self.assertFalse(registry.logged_capacity)

    async def test_release_keeps_the_slot_while_the_worker_never_finishes(self):
        registry = daemon.DeviceRegistry()
        entry = SimpleNamespace(
            worker=asyncio.get_running_loop().create_future(), task=asyncio.get_running_loop().create_future(),
            closed=False, force_closed=True,
        )
        registry.devices["phone"] = entry
        entry.task.set_result(None)
        registry.release("phone", entry)
        self.assertIn("phone", registry.devices)
        entry.worker.set_result(None)
        registry.release("phone", entry)
        self.assertEqual(registry.devices, {})

    async def test_quic_aborts_datagram_transport_before_handshake_yields(self):
        registry = daemon.DeviceRegistry()
        device = SimpleNamespace(serial="phone", devid=7)
        handshaking, released, closed = asyncio.Event(), asyncio.Event(), asyncio.Event()
        transport = SimpleNamespace(abort=Mock(side_effect=released.set))
        client = SimpleNamespace(_transport=transport, _closed=closed, tun=None)

        @asynccontextmanager
        async def fake_connect(*_, create_protocol, **__):
            self.assertIs(create_protocol(object()), client)
            handshaking.set()
            try:
                await asyncio.Future()
            finally:
                await released.wait()
            yield client

        service = SimpleNamespace(hostname="::1", create_quic_listener=AsyncMock(return_value={"port": 1}))

        async def open_tunnel(resources, *_):
            return await daemon.open_quic_tunnel(resources, resources, service)

        key = Mock()
        key.private_bytes.return_value = b"fake key"
        with (patch("qh3.asyncio.client.connect", fake_connect),
              patch("qh3.quic.configuration.QuicConfiguration"),
              patch("cryptography.hazmat.primitives.asymmetric.rsa.generate_private_key", return_value=key),
              patch("pymobiledevice3.ca.make_cert"),
              patch("pymobiledevice3.remote.tunnel_service.RemotePairingQuicTunnel", Mock(
                  MAX_QUIC_DATAGRAM=14000, MAX_IDLE_TIMEOUT=30, return_value=client,
              )),
              patch.object(daemon, "open_usb_tunnel", open_tunnel),
              patch.object(daemon, "TEARDOWN_TIMEOUT", 0.03), self.assertLogs(daemon.LOG, "WARNING")):
            registry.reconcile(0, {"phone": device}, Mock(), None)
            entry = registry.devices["phone"]
            try:
                await asyncio.wait_for(handshaking.wait(), timeout=1)
                await asyncio.wait_for(registry.stop_generation(0), timeout=1)
                transport.abort.assert_called_once_with()
                self.assertTrue(closed.is_set())
            finally:
                released.set()
                await asyncio.gather(entry.worker, return_exceptions=True)

    async def test_lease_stop_during_natural_teardown_still_forces_close(self):
        registry = daemon.DeviceRegistry()
        device = SimpleNamespace(serial="phone", devid=7)
        retiring, forced = asyncio.Event(), asyncio.Event()
        withdrawals = 0

        def publish(_, endpoint):
            nonlocal withdrawals
            if endpoint is None:
                withdrawals += 1
                if withdrawals == 2:
                    retiring.set()

        async def open_tunnel(resources, *_):
            async def stall():
                await asyncio.Future()

            resources.track_abort(forced.set)
            resources.push_async_callback(stall)
            return SimpleNamespace(wait_closed=AsyncMock()), "fd00::7", 50001

        with (patch.object(daemon, "open_usb_tunnel", open_tunnel),
              patch.object(daemon, "TEARDOWN_TIMEOUT", 0.1), self.assertLogs(daemon.LOG, "WARNING")):
            registry.reconcile(0, {"phone": device}, publish, None)
            entry = registry.devices["phone"]
            await asyncio.wait_for(retiring.wait(), timeout=1)
            await asyncio.wait_for(registry.stop_generation(0), timeout=1)
            self.assertTrue(forced.is_set())
            await asyncio.gather(entry.worker, return_exceptions=True)
            self.assertEqual(registry.devices, {})

    async def test_stalled_cleanup_keeps_its_device_slot_and_respects_the_global_cap(self):
        registry = daemon.DeviceRegistry()
        devices = {f"phone{i}": SimpleNamespace(serial=f"PHONE{i}", devid=i) for i in range(3)}
        release = asyncio.Event()
        opened = []
        aborts = []
        established = asyncio.Event()

        async def open_tunnel(resources, device, *_):
            opened.append(device.serial)
            established.set()
            resources.track_abort(aborts.append, device.serial)

            async def stall():
                while not release.is_set():
                    try:
                        await release.wait()
                    except asyncio.CancelledError:
                        continue

            async def wait_closed():
                await asyncio.Future()

            resources.push_async_callback(stall)
            return SimpleNamespace(wait_closed=wait_closed), "fd00::7", 50001

        publish = Mock()
        with (patch.object(daemon, "open_usb_tunnel", open_tunnel), patch.object(daemon, "MAX_DEVICE_TASKS", 2),
              patch.object(daemon, "TEARDOWN_TIMEOUT", 0.02), self.assertLogs(daemon.LOG, "WARNING") as logs):
            registry.reconcile(0, devices, publish, None)
            entries = list(registry.devices.values())
            try:
                await asyncio.wait_for(asyncio.gather(*(entry.established for entry in entries)), timeout=1)
                await asyncio.wait_for(registry.stop_generation(0), timeout=1)
                self.assertCountEqual(aborts, ["PHONE0", "PHONE1"])
                self.assertEqual(sum(not entry.worker.done() for entry in registry.devices.values()), 2)

                for generation in range(1, 5):
                    registry.reconcile(generation, devices, publish, None)
                    await asyncio.sleep(0)
                self.assertCountEqual(opened, ["PHONE0", "PHONE1"])
                self.assertEqual(sum("task limit reached" in line for line in logs.output), 1)
            finally:
                release.set()
                await asyncio.gather(*(entry.worker for entry in entries), return_exceptions=True)

            self.assertEqual(registry.devices, {})
            established.clear()
            registry.reconcile(5, {"phone2": devices["phone2"]}, publish, None)
            try:
                await asyncio.wait_for(established.wait(), timeout=1)
                self.assertEqual(opened[-1], "PHONE2")
            finally:
                await registry.stop_generation(5)
