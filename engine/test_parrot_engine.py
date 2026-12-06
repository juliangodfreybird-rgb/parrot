import asyncio
import time
import unittest
from contextlib import AsyncExitStack, asynccontextmanager

from parrot_engine import Engine, EngineError, LocationSession, exc


class RecordingEngine(Engine):
    def __init__(self):
        super().__init__(lambda event: None)
        self.writes = []
        self.set_started = asyncio.Event()
        self.set_release = asyncio.Event()
        self.set_release.set()

    async def set_location(self, udid, lat, lon, request_id, deadline_ms, **options):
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


class RouteSessionTests(unittest.IsolatedAsyncioTestCase):
    async def test_lost_channel_during_route_set_is_reported_without_reopening(self):
        events = []

        class DroppedChannel:
            closed = False

            async def simulate_location_with_latitude_longitude_(self, lat, lon):
                raise exc.ChannelClosedError()

        class TestEngine(Engine):
            @asynccontextmanager
            async def open_location(self, udid):
                raise AssertionError("A route write tried to reopen the channel")
                yield

            async def session_has_usb(self, session):
                return True

        engine = TestEngine(events.append)
        engine.session = LocationSession("phone", AsyncExitStack(), DroppedChannel(), 1, 7)
        deadline = time.time_ns() // 1_000_000 + 3_000
        request = {"id": 2, "cmd": "set_route_location", "udid": "phone", "lat": 1, "lon": 2,
                   "previous_location_id": 1}
        with self.assertRaises(exc.ChannelClosedError):
            await engine.dispatch(request, deadline)
        self.assertEqual([(event["event"], event["id"]) for event in events], [("session_lost", 2)])

        with self.assertRaises(EngineError) as failure:
            await engine.dispatch(dict(request, id=3, previous_location_id=2), deadline)
        self.assertEqual(failure.exception.code, "device_disconnected")


if __name__ == "__main__":
    unittest.main()
