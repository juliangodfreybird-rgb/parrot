import asyncio
import os
import time
import unittest
from contextlib import AsyncExitStack, asynccontextmanager
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch

from pymobiledevice3.dtx import DTXConnection
from pymobiledevice3.dtx.channel import DTXChannel

import parrot_engine
from parrot_engine import DeviceClass, Engine, EngineError, LocationChannel, LocationSession, exc, find_tunnel


class RecordingEngine(Engine):
    def __init__(self):
        super().__init__(lambda event: None)
        self.writes = []
        self.set_started = asyncio.Event()
        self.set_release = asyncio.Event()
        self.set_release.set()

    async def set_location(self, udid, lat, lon, request_id, deadline_ms, check_current, **options):
        self.set_started.set()
        await self.set_release.wait()
        self.writes.append(("set", lat, lon))

    async def clear_location(self, udid, deadline_ms):
        self.writes.append(("clear",))


class WriteFenceTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.engine = RecordingEngine()
        self.deadline = time.time_ns() // 1_000_000 + 3_000

    def command(self, cmd, udid="phone", **fields):
        return self.engine.dispatch({"id": 1, "cmd": cmd, "udid": udid, **fields}, self.deadline)

    async def test_restore_discards_set_queued_behind_device_command(self):
        async with self.engine.commands_for("phone").hold():
            stale = asyncio.create_task(self.command("set_location", lat=1, lon=2))
            await asyncio.sleep(0)
            restore = asyncio.create_task(self.command("clear_location", udid="PHONE"))
            await asyncio.sleep(0)
            self.assertEqual(self.engine.writes, [])

        await restore
        with self.assertRaisesRegex(EngineError, "cancelled this write"):
            await stale
        self.assertEqual(self.engine.writes, [("clear",)])
        await self.command("set_location", lat=3, lon=4)
        self.assertEqual(self.engine.writes, [("clear",), ("set", 3, 4)])

    async def test_fence_waits_for_executing_set_before_teleport(self):
        self.engine.set_release.clear()
        active = asyncio.create_task(self.command("set_location", lat=1, lon=2))
        await self.engine.set_started.wait()
        stale = asyncio.create_task(self.command("set_location", lat=3, lon=4))
        await asyncio.sleep(0)
        fence = asyncio.create_task(self.command("fence_location_writes"))
        await asyncio.sleep(0)
        self.assertFalse(fence.done())
        self.engine.set_release.set()
        await fence
        await self.command("set_location", lat=5, lon=6)
        await active
        with self.assertRaisesRegex(EngineError, "cancelled this write"):
            await stale
        self.assertEqual(self.engine.writes, [("set", 1, 2), ("set", 5, 6)])

    async def test_fence_can_discard_queued_set_while_status_still_holds_device(self):
        async with self.engine.commands_for("phone").hold():
            stale = asyncio.create_task(self.command("set_location", lat=1, lon=2))
            await asyncio.sleep(0)
            await self.command("fence_location_writes")
            self.assertEqual(self.engine.writes, [])
        with self.assertRaisesRegex(EngineError, "cancelled this write"):
            await stale

    async def test_fence_invalidates_bind_during_usb_lookup(self):
        lookup_started = asyncio.Event()
        finish_lookup = asyncio.Event()

        async def usb_devices():
            lookup_started.set()
            await finish_lookup.wait()
            return [SimpleNamespace(serial="phone", devid=7)]

        with patch("parrot_engine.usb_devices", usb_devices):
            binding = asyncio.create_task(self.command("bind_route_location"))
            await lookup_started.wait()
            await self.command("fence_location_writes", udid="PHONE")
            finish_lookup.set()
            with self.assertRaisesRegex(EngineError, "cancelled this write"):
                await binding
        self.assertEqual(self.engine.route_watchers, {})


class DispatchFenceTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.engine = Engine(lambda event: None)
        self.writer = Mock(drain=AsyncMock())
        self.connection = DTXConnection(asyncio.StreamReader(), self.writer)
        channel = DTXChannel(1, LocationChannel.IDENTIFIER, self.connection)
        self.engine.session = LocationSession("phone", AsyncExitStack(), LocationChannel({"channel": channel}), 1, 7)
        self.checked_usb = asyncio.Event()

        async def session_has_usb(session):
            self.checked_usb.set()
            return True

        self.engine.session_has_usb = session_has_usb
        self.deadline = time.time_ns() // 1_000_000 + 3_000

    def command(self, cmd, **fields):
        return self.engine.dispatch({"id": 2, "cmd": cmd, "udid": "phone", **fields}, self.deadline)

    async def test_timed_out_fence_still_invalidates_set_waiting_for_dtx_send(self):
        async with self.connection._send_lock:
            pending = asyncio.create_task(self.command("set_location", lat=1, lon=2))
            await self.checked_usb.wait()
            with self.assertRaises(TimeoutError):
                await asyncio.wait_for(self.command("fence_location_writes"), 0.01)

        with self.assertRaisesRegex(EngineError, "cancelled this write"):
            await pending
        self.writer.write.assert_not_called()
        self.assertFalse(self.engine.uncertain_locations)

    async def test_fence_is_uncertain_after_a_sent_write_times_out(self):
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(self.command("set_location", lat=1, lon=2), 0.01)
        self.writer.write.assert_called()
        self.assertEqual(await self.command("fence_location_writes"), {"location_uncertain": True, "last_applied_request_id": None})

        self.engine.clear_location = AsyncMock()
        await self.command("clear_location")
        self.engine.clear_location.assert_awaited_once()
        self.assertEqual(await self.command("fence_location_writes"), {"location_uncertain": False, "last_applied_request_id": None})


    async def test_a_new_acknowledged_set_clears_write_uncertainty(self):
        self.engine.uncertain_locations.add("phone")

        async def acknowledge(lat, lon, before_send):
            before_send()

        self.engine.session.channel.send_location = AsyncMock(side_effect=acknowledge)
        await self.command("set_route_location", lat=1, lon=2, usb_device_id=7, id=23)
        self.assertEqual(
            await self.command("fence_location_writes", udid="PHONE", id=24),
            {"location_uncertain": False, "last_applied_request_id": 23},
        )


class RouteSessionTests(unittest.IsolatedAsyncioTestCase):
    async def test_first_route_write_rejects_detach_or_reattach_during_usb_open(self):
        for replacement_during_open in (False, True):
            with self.subTest(replacement_during_open=replacement_during_open):
                engine = Engine(lambda event: None)
                deadline = time.time_ns() // 1_000_000 + 3_000
                original = SimpleNamespace(serial="phone", devid=7)
                replacement = SimpleNamespace(serial="phone", devid=8)
                client = AsyncMock()
                client.__aenter__.return_value = client
                client.device_class = DeviceClass.IPHONE
                client.identifier = "phone"
                client.service.mux_device = replacement
                with patch("parrot_engine.usb_devices", AsyncMock(return_value=[original])) as usb, \
                     patch("parrot_engine.create_using_usbmux", AsyncMock(return_value=client)) as open_usb, \
                     patch("parrot_engine.require_developer_access", AsyncMock()) as require_access:
                    binding = await engine.dispatch({"id": 1, "cmd": "bind_route_location", "udid": "phone"}, deadline)
                    try:
                        self.assertEqual(binding, {"usb_device_id": 7})
                        if not replacement_during_open:
                            usb.return_value = [replacement]
                        with self.assertRaises(EngineError) as failure:
                            await engine.dispatch({"id": 2, "cmd": "set_route_location", "udid": "phone",
                                                   "lat": 1, "lon": 2, **binding}, deadline)
                        self.assertEqual(failure.exception.code, "device_disconnected")
                        self.assertEqual(open_usb.await_count, int(replacement_during_open))
                        require_access.assert_not_awaited()
                        self.assertIsNone(engine.session)
                    finally:
                        await engine.shutdown(None, deadline)

    async def test_route_binding_reports_usb_loss_before_opening_a_location_channel(self):
        events = []
        lost = asyncio.Event()

        def record(event):
            events.append(event)
            lost.set()

        engine = Engine(record)
        deadline = time.time_ns() // 1_000_000 + 3_000
        with patch("parrot_engine.usb_devices", AsyncMock(side_effect=[
            [SimpleNamespace(serial="phone", devid=7)], [SimpleNamespace(serial="phone", devid=8)],
        ])):
            await engine.dispatch({"id": 1, "cmd": "bind_route_location", "udid": "phone"}, deadline)
            await asyncio.wait_for(lost.wait(), 0.5)
        self.assertEqual([(event["event"], event["id"]) for event in events], [("session_lost", 1)])
        self.assertIsNone(engine.session)

    async def test_lost_channel_during_route_set_is_reported_without_reopening(self):
        events = []

        class DroppedChannel:
            closed = False

            async def send_location(self, lat, lon, before_send):
                before_send()
                raise exc.ChannelClosedError()

        class TestEngine(Engine):
            @asynccontextmanager
            async def open_location(self, udid, usb_device_id=None):
                raise AssertionError("A route write tried to reopen the channel")
                yield

            async def session_has_usb(self, session):
                return True

        engine = TestEngine(events.append)
        engine.session = LocationSession("phone", AsyncExitStack(), DroppedChannel(), 1, 7)
        deadline = time.time_ns() // 1_000_000 + 3_000
        request = {"id": 2, "cmd": "set_route_location", "udid": "phone", "lat": 1, "lon": 2,
                   "previous_location_id": 1, "usb_device_id": 7}
        with self.assertRaises(exc.ChannelClosedError):
            await engine.dispatch(request, deadline)
        self.assertEqual([(event["event"], event["id"]) for event in events], [("session_lost", 2)])

        with self.assertRaises(EngineError) as failure:
            await engine.dispatch(dict(request, id=3, previous_location_id=2), deadline)
        self.assertEqual(failure.exception.code, "device_disconnected")


class TunnelDiscoveryTests(unittest.IsolatedAsyncioTestCase):
    async def test_managed_listing_only_uses_the_selected_usb_phone(self):
        listing = {
            "PHONE": {"tunnel-address": "fd00::1", "tunnel-port": 62078},
            "other": {"tunnel-address": "fd00::2", "tunnel-port": 62079},
        }
        with (patch("parrot_engine.SERVICE_PLIST") as installed,
              patch("parrot_engine.managed_tunnels", AsyncMock(return_value=listing)),
              patch("parrot_engine.stock_tunnels") as stock,
              patch("parrot_engine.connect_tunnel", AsyncMock(return_value="selected")) as connect):
            installed.exists.return_value = True
            self.assertEqual(await find_tunnel(SimpleNamespace(identifier="Phone")), "selected")
            connect.assert_awaited_once_with("phone", "fd00::1", 62078, name="Parrot USB")
            stock.assert_not_called()

    async def test_managed_service_failure_never_uses_stock_http(self):
        with (patch("parrot_engine.SERVICE_PLIST") as installed,
              patch.dict(os.environ, {"PARROT_DEV_TUNNELD": "1"}),
              patch("parrot_engine.managed_tunnels", AsyncMock(side_effect=exc.TunneldConnectionError)),
              patch("parrot_engine.stock_tunnels") as stock):
            installed.exists.return_value = True
            with self.assertRaises(exc.TunneldConnectionError):
                await find_tunnel(SimpleNamespace(identifier="phone"))
            stock.assert_not_called()

    async def test_stock_listing_requires_exact_developer_opt_in(self):
        for value in (None, "", "true"):
            with (self.subTest(value=value),
                  patch("parrot_engine.managed_service_installed", return_value=False),
                  patch.dict(os.environ, {}, clear=True),
                  patch("parrot_engine.stock_tunnels") as stock):
                if value is not None:
                    os.environ["PARROT_DEV_TUNNELD"] = value
                with self.assertRaises(exc.TunneldConnectionError):
                    await find_tunnel(SimpleNamespace(identifier="phone"))
                stock.assert_not_called()

    async def test_stock_listing_keeps_its_usb_filter(self):
        listing = {"phone": [
            {"tunnel-address": "fd00::2", "tunnel-port": 62079, "interface": "usbmux-phone-Network"},
            {"tunnel-address": "fd00::1", "tunnel-port": 62078, "interface": "usbmux-PHONE-USB"},
        ]}
        with (patch("parrot_engine.SERVICE_PLIST") as plist,
              patch("parrot_engine.SERVICE_HOME") as support,
              patch.dict(os.environ, {"PARROT_DEV_TUNNELD": "1"}),
              patch("parrot_engine.stock_tunnels", return_value=listing),
              patch("parrot_engine.get_os_utils") as os_utils,
              patch("parrot_engine.connect_tunnel", AsyncMock(return_value="selected")) as connect):
            plist.exists.return_value = False
            support.__truediv__.return_value.exists.return_value = False
            os_utils.return_value.usb_rsd_addresses.return_value = {}
            self.assertEqual(await find_tunnel(SimpleNamespace(identifier="phone")), "selected")
            connect.assert_awaited_once_with("phone", "fd00::1", 62078,
                                             name="usbmux-PHONE-USB", auxiliary_metadata=None)

    async def test_lease_request_is_only_sent_to_root(self):
        reader = SimpleNamespace(readuntil=AsyncMock(return_value=b"{}\n"))
        writer = Mock(drain=AsyncMock())
        with (patch("parrot_engine.asyncio.open_unix_connection", AsyncMock(return_value=(reader, writer))),
              patch("parrot_engine.tunnel_server_uid", side_effect=[os.getuid(), 0])):
            with self.assertRaises(exc.TunneldConnectionError):
                await parrot_engine.managed_tunnels("fake.sock")
            writer.write.assert_not_called()
            self.assertEqual(await parrot_engine.managed_tunnels("fake.sock"), {})
            writer.write.assert_called_once_with(b"L")
            self.assertEqual(writer.close.call_count, 2)

    async def test_idle_engine_renews_and_stops_renewing_on_exit(self):
        renewed = asyncio.Event()

        async def serve(*_):
            await asyncio.wait_for(renewed.wait(), timeout=1)

        # Signal from the second mocked socket exchange, after a renewal interval.
        async def reply(_):
            if listing.await_count == 2:
                renewed.set()
            return {}

        listing = AsyncMock(side_effect=reply)
        with (patch("parrot_engine.managed_service_installed", return_value=True),
              patch("parrot_engine.managed_tunnels", listing),
              patch("parrot_engine.LEASE_RENEWAL_INTERVAL", 0.02),
              patch("parrot_engine.serve", serve)):
            await parrot_engine.run(0, 1)
            await asyncio.sleep(0.04)
            self.assertEqual(listing.await_count, 2)


if __name__ == "__main__":
    unittest.main()
