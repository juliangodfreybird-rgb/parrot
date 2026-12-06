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
        self.plist = self.root / "Library/LaunchDaemons/app.parrot.tunneld.plist"
        self.logs = self.root / "Library/Logs/Parrot"

    def installer(self, action, *, check=True):
        return subprocess.run(
            ["/bin/sh", HERE / "install-connection.sh", action, str(os.getuid())],
            env={"PARROT_INSTALL_ROOT": str(self.root)}, check=check, capture_output=True, text=True,
        )

    def test_install_repair_and_uninstall(self):
        self.installer("install")
        first = (self.support / "runtime").resolve()
        self.assertTrue(first.is_dir())
        manifest = plistlib.loads(self.plist.read_bytes())
        self.assertEqual(manifest["Label"], "app.parrot.tunneld")
        self.assertEqual(manifest["ProgramArguments"], [
            str(first / "venv/bin/python3.14"), "-I", "-B", str(first / "tunnel_daemon.py"),
            str(self.support / "run/tunnels.sock"), str(self.logs / "tunneld.log"), str(os.getuid()),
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
            (self.support / "state", 0o700), (self.logs, 0o750), (self.plist, 0o644),
            (first, 0o755), (first / "python/bin/python3.14", 0o755),
            (first / "venv/bin/python3.14", 0o755), (first / "tunnel_daemon.py", 0o644),
        ]:
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), mode, path)
        log = self.logs / "tunneld.log"
        log.write_text("a log")
        (self.support / "run/tunnels.sock").touch()
        self.installer("install")
        self.assertFalse(first.exists())
        self.assertEqual(len(list(self.support.glob("runtime.*"))), 1)
        self.assertEqual(log.read_text(), "a log")
        self.installer("uninstall")
        self.installer("uninstall")
        self.assertFalse(self.plist.exists())
        self.assertFalse(self.support.exists())
        self.assertFalse(self.logs.exists())
        self.assertEqual(list(self.plist.parent.iterdir()), [])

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


class SocketListingTests(unittest.TestCase):
    def test_only_configured_uid_gets_list_even_if_peer_sends_a_command(self):
        state = {"phone": {"tunnel-address": "fd00::7", "tunnel-port": 50001}}
        allowed = Mock()
        allowed.recv.side_effect = AssertionError("the daemon must not read commands")
        daemon.reply_to_peer(allowed, 501, state, identify=lambda _: 501)
        self.assertEqual(json.loads(allowed.sendall.call_args.args[0]), state)
        allowed.close.assert_called_once()
        allowed.recv.assert_not_called()
        for uid in (0, 502):
            denied = Mock()
            daemon.reply_to_peer(denied, 501, state, identify=lambda _: uid)
            denied.sendall.assert_not_called()
            denied.close.assert_called_once()

    def test_kernel_peer_credentials_and_empty_snapshot(self):
        server, client = socket.socketpair()
        with client:
            self.assertEqual(daemon.peer_uid(server), os.geteuid())
            daemon.reply_to_peer(server, os.geteuid(), {})
            self.assertEqual(client.recv(1024), b"{}\n")
            self.assertEqual(client.recv(1024), b"")

    def test_credential_failure_is_closed_without_a_reply(self):
        peer = Mock()
        daemon.reply_to_peer(peer, 501, {}, identify=Mock(side_effect=OSError))
        peer.sendall.assert_not_called()
        peer.close.assert_called_once()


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
        endpoints = {}
        waiting = asyncio.Event()
        closed = asyncio.Event()

        async def wait_closed():
            waiting.set()
            await closed.wait()

        tunnel = SimpleNamespace(address="fd00::7", port=50001, client=SimpleNamespace(wait_closed=wait_closed))
        with patch.object(daemon, "open_usb_tunnel", AsyncMock(return_value=tunnel)):
            device = SimpleNamespace(serial="PHONE", devid=7)
            task = asyncio.create_task(daemon.maintain_tunnel(device, endpoints, asyncio.Lock(), None))
            await asyncio.wait_for(waiting.wait(), timeout=1)
            self.assertEqual(endpoints, {"phone": {"tunnel-address": "fd00::7", "tunnel-port": 50001}})
            closed.set()
            await asyncio.wait_for(task, timeout=1)
            self.assertEqual(endpoints, {})
