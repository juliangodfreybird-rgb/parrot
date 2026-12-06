import Darwin
import Foundation
import os
import Testing
@testable import ParrotCore

@Suite struct EngineClientTests {
    /// Upper bound for requests expected to succeed. Each one may include spawning the Python
    /// helper, whose start-up latency balloons while the whole suite runs in parallel. Success
    /// returns as soon as the helper answers, so a large bound costs nothing; behaviour that depends
    /// on a deadline expiring uses an explicit short deadline or an injected one instead.
    private static let ready = Duration.seconds(60)

    @Test func matchesOutOfOrderRepliesByIDAndSendsEpochDeadlines() async throws {
        try await withHelper { client, _ in
            async let first: Echo = client.request(.ping, udid: "first", timeout: Self.ready)
            async let second: Echo = client.request(.ping, udid: "second", timeout: Self.ready)
            let (firstReply, secondReply) = try await (first, second)
            #expect(firstReply.udid == "first")
            #expect(secondReply.udid == "second")
            #expect(firstReply.id != secondReply.id)
            #expect(firstReply.pid == secondReply.pid)
        }
    }

    @Test func timesOutAndIgnoresALateReply() async throws {
        try await withHelper { client, _ in
            // Start the helper first so the short deadline below measures only the silent reply.
            let _: Echo = try await client.request(.ping, udid: "echo", timeout: Self.ready)
            do {
                let _: Echo = try await client.request(.ping, udid: "silent", timeout: .milliseconds(500))
                Issue.record("The silent request should time out.")
            } catch EngineClientError.timeout(.ping) {
                // The timeout ends this request while the helper remains usable.
            }

            let reply: Echo = try await client.request(.ping, udid: "echo", timeout: Self.ready)
            #expect(reply.udid == "echo")
        }
    }

    @Test func helperDeathFailsItsRequestsAndTheNextRequestRestartsIt() async throws {
        try await withHelper { client, _ in
            let (initial, initialSession): (Echo, LocationSessionID) = try await client.requestWithSession(
                .setLocation, udid: "echo", deadline: .now + Self.ready
            )

            async let waiting: Bool = stops(client, udid: "waiting")
            async let dying: Bool = stops(client, udid: "die")
            let (firstStopped, secondStopped) = await (waiting, dying)
            #expect(firstStopped && secondStopped)

            let stopped = await stoppedGeneration(client)
            #expect(stopped == initialSession.generation)
            let (restarted, restartedSession): (Echo, LocationSessionID) = try await client.requestWithSession(
                .clearLocation, udid: "echo", deadline: .now + Self.ready
            )
            #expect(restarted.pid != initial.pid)
            #expect(restarted.udid == initial.udid)
            #expect(restartedSession.generation != initialSession.generation)
        }
    }

    @Test func firstRouteWriteAndFenceRejectAReplacementHelper() async throws {
        try await withHelper { client, _ in
            let (attachment, initialSession): (RouteBindingResult, LocationSessionID) = try await client.requestWithSession(
                .bindRouteLocation, udid: "echo", deadline: .now + Self.ready
            )
            let binding = RouteLocationBinding(session: initialSession, usbDeviceID: attachment.usbDeviceID)
            #expect(await stops(client, udid: "die-now"))
            let (_, replacement): (Echo, LocationSessionID) = try await client.requestWithSession(
                .ping, udid: "echo", deadline: .now + Self.ready
            )
            #expect(replacement.generation != initialSession.generation)

            do {
                let _: (Echo, LocationSessionID) = try await client.requestWithSession(
                    .setRouteLocation, udid: "echo", deadline: .now + Self.ready, binding: binding
                )
                Issue.record("The first write must stay on the bound helper.")
            } catch EngineClientError.stopped {}
            #expect(await client.fenceLocationWrites(udid: "echo", binding: binding) == .locationUncertain)
            let reply: Echo = try await client.request(.ping, udid: "echo", timeout: Self.ready)
            #expect(reply.udid == "echo")
        }
    }

    @Test func deliversUnsolicitedEventsAndRequestProgress() async throws {
        try await withHelper { client, _ in
            let progress = OSAllocatedUnfairLock(initialState: [Double?]())
            let (_, session): (EmptyResult, LocationSessionID) = try await client.requestWithSession(
                .mount, udid: "events", deadline: .now + Self.ready
            ) { fraction in
                progress.withLock { $0.append(fraction) }
            }
            #expect(progress.withLock { $0 } == [nil, 0.5])
            // Wait (bounded) for both events instead of assuming they arrived before shutdown.
            let lost = EngineEvent.sessionLost(udid: "events", session: session, reason: "Cable disconnected.")
            let wanted: [EngineEvent] = [lost, .log("Fake helper diagnostic")]
            let collector = Task { () -> [EngineEvent] in
                var seen: [EngineEvent] = []
                for await event in client.events {
                    seen.append(event)
                    if wanted.allSatisfy({ seen.contains($0) }) { break }
                }
                return seen
            }
            let timeout = Task {
                try? await Task.sleep(for: .seconds(10))
                collector.cancel()
            }
            let events = await collector.value
            timeout.cancel()
            #expect(events.contains(lost))
            #expect(events.contains(.log("Fake helper diagnostic")))
        }
    }

    @Test(arguments: ["malformed", "bad-payload", "fragment"])
    func invalidLineFailsTheConnection(mode: String) async throws {
        try await withHelper { client, _ in
            let initial: Echo = try await client.request(.ping, udid: "echo", timeout: Self.ready)
            do {
                let _: Echo = try await client.request(.ping, udid: mode, timeout: Self.ready)
                Issue.record("The invalid frame should fail the request.")
            } catch EngineClientError.invalidResponse {
                // A valid reply on the retired connection cannot rescue the request.
            }

            let restarted: Echo = try await client.request(.ping, udid: "echo", timeout: Self.ready)
            #expect(restarted.pid != initial.pid)
        }
    }

    @Test(arguments: [false, true])
    func fenceSettlesCancelledRouteRequestsAndPreservesCompletedAcknowledgements(_ applied: Bool) async throws {
        try await withHelper { client, _ in
            let mode = applied ? "fence-applied" : "fence-discarded"
            let (attachment, boundSession): (RouteBindingResult, LocationSessionID) = try await client.requestWithSession(
                .bindRouteLocation, udid: mode, deadline: .now + Self.ready
            )
            let binding = RouteLocationBinding(session: boundSession, usbDeviceID: attachment.usbDeviceID)
            let (submissions, submitted) = AsyncStream<LocationSessionID>.makeStream()
            let routeWrite = Task {
                let result: (Echo, LocationSessionID) = try await client.requestWithSession(
                    .setRouteLocation, udid: mode, deadline: .now + .seconds(10),
                    binding: binding, onSubmit: { submitted.yield($0) }
                )
                return result
            }
            var iterator = submissions.makeAsyncIterator()
            let session = try #require(await iterator.next())
            routeWrite.cancel()
            #expect(await client.fenceLocationWrites(udid: mode, binding: binding) == .settled)
            switch await routeWrite.result {
            case let .success((reply, acknowledged)):
                #expect(applied)
                #expect(reply.udid == mode)
                #expect(acknowledged == session)
            case let .failure(error):
                #expect(!applied)
                #expect(error is CancellationError)
            }
        }
    }

    @Test(arguments: ["fence-applied", "fence-discarded", "fence-id-only", "fence-inconsistent"])
    func reconcilesTimedOutRouteWritesFromTheFence(_ mode: String) async throws {
        try await withHelper { client, _ in
            let binding = try await bind(client, udid: mode)
            let coordinate = Coordinate(latitude: 10, longitude: 20)
            let (submissions, submitted) = AsyncStream<LocationSessionID>.makeStream()
            defer { submitted.finish() }
            let write = Task {
                let _: (Echo, LocationSessionID) = try await client.requestWithSession(
                    .setRouteLocation, udid: mode, lat: coordinate.latitude, lon: coordinate.longitude,
                    deadline: .now + .milliseconds(500), binding: binding, onSubmit: { submitted.yield($0) }
                )
            }
            var iterator = submissions.makeAsyncIterator()
            let session = try #require(await iterator.next())
            do {
                try await write.value
                Issue.record("Expected the write to time out before fencing.")
            } catch EngineClientError.timeout(.setRouteLocation) {}
            let settlement = await client.reconcileLocationWrites(udid: mode, binding: binding)
            switch mode {
            case "fence-discarded":
                #expect(settlement == .settled(nil))
            case "fence-inconsistent":
                #expect(settlement == .locationUncertain)
            default:
                #expect(settlement == .settled(.init(coordinate: coordinate, udid: mode, session: session)))
            }
        }
    }

    @Test func reconcilesAFailedReplyWhenTheFenceReportsTheWriteApplied() async throws {
        try await withHelper { client, _ in
            let udid = "fence-after-error"
            let binding = try await bind(client, udid: udid)
            let coordinate = Coordinate(latitude: 10, longitude: 20)
            let (submissions, submitted) = AsyncStream<LocationSessionID>.makeStream()
            defer { submitted.finish() }
            do {
                let _: (Echo, LocationSessionID) = try await client.requestWithSession(
                    .setRouteLocation, udid: udid, lat: coordinate.latitude, lon: coordinate.longitude,
                    deadline: .now + Self.ready, binding: binding, onSubmit: { submitted.yield($0) }
                )
                Issue.record("Expected a failed route reply.")
            } catch let error as EngineFailure {
                #expect(error.code == "timed_out")
            }
            var iterator = submissions.makeAsyncIterator()
            let session = try #require(await iterator.next())
            #expect(await client.reconcileLocationWrites(udid: udid, binding: binding) ==
                    .settled(.init(coordinate: coordinate, udid: udid, session: session)))
        }
    }

    @Test func fenceBypassesTheFullPendingQueue() async throws {
        try await withHelper { client, _ in
            let binding = try await bind(client, udid: "echo")
            try await withFullQueue(client, udid: "held") {
                #expect(await client.fenceLocationWrites(udid: "echo", binding: binding) == .settled)
            }
            do {
                let _: (Echo, LocationSessionID) = try await client.requestWithSession(
                    .setRouteLocation, udid: "echo", deadline: .now + Self.ready, binding: binding
                )
                Issue.record("The fenced binding must reject later writes.")
            } catch is CancellationError {}
        }
    }

    @Test(arguments: [false, true])
    func revocationDropsAQueuedRouteFrameWhileTheHelperIsNotReading(_ revokeWithFence: Bool) async throws {
        try await withHelper { client, directory in
            let udid = "revocable"
            let binding = try await bind(client, udid: udid)
            let _: Echo = try await client.request(.ping, udid: "pause-reader", timeout: Self.ready)
            let resume = directory.appendingPathComponent("resume-reading")
            defer { try? Data().write(to: resume) }
            // The helper is paused and these frames exceed the pipe's capacity.
            try await withQueuedPings(client, count: 16, udid: String(repeating: "x", count: 12_000)) {
                let token = RouteDeliveryToken()
                let (submissions, submitted) = AsyncStream<Bool>.makeStream()
                let write = Task {
                    do {
                        let _: (Echo, LocationSessionID) = try await client.requestWithSession(
                            .setRouteLocation, udid: udid, lat: 10, lon: 20,
                            deadline: .now + .seconds(5), binding: binding, deliveryToken: token,
                            onSubmit: { _ in submitted.yield(true) }
                        )
                    } catch {
                        submitted.yield(false)
                        throw error
                    }
                }
                defer { submitted.finish() }
                var iterator = submissions.makeAsyncIterator()
                try #require(await iterator.next() == true)

                let fence: Task<RouteWriteSettlement, Never>?
                if revokeWithFence {
                    fence = Task { await client.reconcileLocationWrites(udid: udid, binding: binding) }
                    let deadline = ContinuousClock.now + .seconds(2)
                    while !token.isRevoked && ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                } else {
                    fence = nil
                    token.revoke()
                }
                #expect(token.isRevoked)
                try Data().write(to: resume)
                do {
                    try await write.value
                    Issue.record("Expected a revoked route write to return without sending a frame.")
                } catch is RouteWriteNotSent {}

                if let fence { #expect(await fence.value == .settled(nil)) }
                let _: Echo = try await client.request(.ping, udid: "echo", timeout: Self.ready)
                #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("route-frame-seen").path))
            }
        }
    }

    @Test func revokedBindNeverReachesTheHelperWhileItsReaderIsPaused() async throws {
        try await withHelper { client, directory in
            let service = EngineLocationService(client: client)
            let _: Echo = try await client.request(.ping, udid: "pause-reader", timeout: Self.ready)
            let resume = directory.appendingPathComponent("resume-reading")
            defer { try? Data().write(to: resume) }

            try await withQueuedPings(client, count: 16, udid: String(repeating: "x", count: 12_000)) {
                let token = RouteDeliveryToken()
                let (submissions, submitted) = AsyncStream<Bool>.makeStream()
                let bind = Task {
                    defer { submitted.finish() }
                    return try await service.bindRouteLocation(udid: "revocable-bind", deliveryToken: token) { _ in
                        submitted.yield(true)
                    }
                }
                var iterator = submissions.makeAsyncIterator()
                try #require(await iterator.next() == true)
                token.revoke()
                try Data().write(to: resume)

                #expect(try await bind.value == nil)
                let _: Echo = try await client.request(.ping, udid: "echo", timeout: Self.ready)
                #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("bind-frame-seen").path))
            }
        }
    }

    @Test(arguments: [false, true])
    func fenceDeadlineReapsTheUnresponsiveHelper(_ blockedWriter: Bool) async throws {
        let (armed, didArm) = AsyncStream<Void>.makeStream()
        let (deadlines, expire) = AsyncStream<Void>.makeStream()
        try await withHelper(makeClient: { directory in
            EngineClient(engineDirectory: directory) { _ in
                didArm.yield(())
                var iterator = deadlines.makeAsyncIterator()
                _ = await iterator.next()
            }
        }) { client, directory in
            let binding = try await bind(client, udid: "echo")
            let child: Echo = try await client.request(
                .ping, udid: blockedWriter ? "block-reader" : "block-reply", timeout: Self.ready
            )
            let checkFence = {
                let fence = Task { await client.fenceLocationWrites(udid: "echo", binding: binding) }
                var iterator = armed.makeAsyncIterator()
                _ = await iterator.next()
                let files = FileManager.default
                let seen = directory.appendingPathComponent("fence-seen").path
                if !blockedWriter {
                    let limit = ContinuousClock.now + .seconds(10)
                    while !files.fileExists(atPath: seen) && ContinuousClock.now < limit {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(files.fileExists(atPath: seen))
                }
                expire.yield(())
                #expect(await fence.value == .locationUncertain)
                let probe = kill(pid_t(child.pid), 0)
                let probeError = errno
                #expect(probe == -1)
                #expect(probeError == ESRCH)
                #expect(files.fileExists(atPath: seen) == !blockedWriter)
                try Data().write(to: directory.appendingPathComponent("allow-late-write"))
                #expect(!files.fileExists(atPath: directory.appendingPathComponent("late-write").path))
            }
            if blockedWriter {
                // Enough queued bytes to fill the pipe while the helper has stopped reading.
                try await withFullQueue(client, udid: String(repeating: "x", count: 12_000), run: checkFence)
            } else {
                try await checkFence()
            }
            let replacement: Echo = try await client.request(.ping, udid: "echo", timeout: Self.ready)
            #expect(replacement.pid != child.pid)
        }
    }

    private func bind(_ client: EngineClient, udid: String) async throws -> RouteLocationBinding {
        let (result, session): (RouteBindingResult, LocationSessionID) = try await client.requestWithSession(
            .bindRouteLocation, udid: udid, deadline: .now + Self.ready
        )
        return RouteLocationBinding(session: session, usbDeviceID: result.usbDeviceID)
    }

    private func withFullQueue(
        _ client: EngineClient, udid: String, run: () async throws -> Void
    ) async throws {
        try await withQueuedPings(client, count: 32, udid: udid) {
            do {
                let _: Echo = try await client.request(.ping, udid: "echo")
                Issue.record("The normal request queue should be full.")
            } catch EngineClientError.busy {}
            try await run()
        }
    }

    private func withQueuedPings(
        _ client: EngineClient, count: Int, udid: String, run: () async throws -> Void
    ) async throws {
        let (submissions, submitted) = AsyncStream<Bool>.makeStream()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<count {
                group.addTask {
                    do {
                        let _: (Echo, LocationSessionID) = try await client.requestWithSession(
                            .ping, udid: udid, deadline: .now + .seconds(10),
                            onSubmit: { _ in submitted.yield(true) }
                        )
                    } catch {
                        submitted.yield(false)
                    }
                }
            }
            defer { group.cancelAll() }
            var iterator = submissions.makeAsyncIterator()
            for _ in 0..<count { try #require(await iterator.next() == true) }
            try await run()
        }
    }

    @Test func droppingTheClientLetsTheHelperCleanUpOnEOF() async throws {
        try await withHelper { _, directory in
            var client: EngineClient? = EngineClient(engineDirectory: directory)
            let reply: Echo? = try await client?.request(.ping, udid: "echo", timeout: Self.ready)
            let child = try #require(reply)
            client = nil

            let deadline = ContinuousClock.now + Self.ready
            let marker = directory.appendingPathComponent("saw-stdin-eof").path
            while ContinuousClock.now < deadline {
                if FileManager.default.fileExists(atPath: marker), kill(pid_t(child.pid), 0) == -1, errno == ESRCH {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("Expected the helper to see EOF and be reaped.")
        }
    }

    @Test func shutdownWaitsForCleanupAndDoesNotRestart() async throws {
        try await withHelper { client, directory in
            let _: Echo = try await client.request(.ping, udid: "echo", timeout: Self.ready)
            #expect(await client.shutdown(restoring: "slow-clear", deadline: .now + .seconds(7)))
            let marker = directory.appendingPathComponent("cleared-udid")
            let target = try String(contentsOf: marker, encoding: .utf8)
            #expect(target == "slow-clear")
            #expect(await stops(client, udid: "echo"))
            let events = await recordedEvents(client)
            #expect(!events.contains { if case .engineStopped = $0 { true } else { false } })
        }
    }

    @Test func shutdownCanStartAHelperForAKnownTargetAndReportsFailedCleanup() async throws {
        try await withHelper { client, directory in
            #expect(await !client.shutdown(restoring: "cannot-clear", deadline: .now + Self.ready))
            let marker = directory.appendingPathComponent("attempted-udid")
            let target = try String(contentsOf: marker, encoding: .utf8)
            #expect(target == "cannot-clear")
        }
    }

    @Test func shutdownRetriesOnAReplacementIfTheHelperDiesBeforeClearing() async throws {
        try await withHelper { client, directory in
            let _: Echo = try await client.request(.ping, udid: "echo", timeout: Self.ready)
            #expect(await client.shutdown(restoring: "die-before-clear", deadline: .now + Self.ready))
            let marker = directory.appendingPathComponent("cleared-udid")
            let target = try String(contentsOf: marker, encoding: .utf8)
            #expect(target == "die-before-clear")
        }
    }

    private struct Echo: Codable, Sendable {
        let udid: String
        let id: Int
        let pid: Int
    }

    private func stops(_ client: EngineClient, udid: String) async -> Bool {
        do {
            let _: Echo = try await client.request(.ping, udid: udid, timeout: Self.ready)
            return false
        } catch EngineClientError.stopped {
            return true
        } catch {
            return false
        }
    }

    private func stoppedGeneration(_ client: EngineClient) async -> UUID? {
        await withTaskGroup(of: UUID?.self) { group in
            group.addTask {
                for await event in client.events {
                    if case let .engineStopped(generation) = event { return generation }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return nil
            }
            let generation = await group.next()
            group.cancelAll()
            return generation ?? nil
        }
    }

    private func recordedEvents(_ client: EngineClient) async -> [EngineEvent] {
        var events: [EngineEvent] = []
        for await event in client.events {
            events.append(event)
        }
        return events
    }

    private func withHelper(
        makeClient: (URL) -> EngineClient = { EngineClient(engineDirectory: $0) },
        _ run: (EngineClient, URL) async throws -> Void
    ) async throws {
        let files = FileManager.default
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build").appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bin = directory.appendingPathComponent(".venv/bin", isDirectory: true)
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }

        // Use the interpreter directly. The /usr/bin shim dispatches by executable name,
        // and the local engine virtualenv may be shared with another worktree.
        let developers = [ProcessInfo.processInfo.environment["DEVELOPER_DIR"],
                          "/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools"]
        let python = try #require(developers.compactMap { $0 }
            .map { URL(fileURLWithPath: $0).appendingPathComponent("usr/bin/python3") }
            .first { files.isExecutableFile(atPath: $0.path) })
        try files.createSymbolicLink(at: bin.appendingPathComponent("python"), withDestinationURL: python)
        try Self.fixture.write(to: directory.appendingPathComponent("parrot_engine.py"), atomically: true, encoding: .utf8)

        let client = makeClient(directory)
        do {
            try await run(client, directory)
            await client.shutdown()
        } catch {
            await client.shutdown()
            throw error
        }
    }

    // Written at runtime so the fixture requires no SwiftPM resource declaration.
    private static let fixture = #"""
        import json
        import os
        from pathlib import Path
        import signal
        import sys
        import time

        paired_requests = []
        exit_requests = []
        silent_request = None
        route_write = None
        block_reply = False

        def send(message, end="\n"):
            print(json.dumps(message), end=end, flush=True)

        def echo(request):
            send({"id": request["id"], "ok": True, "data": {
                "id": request["id"], "udid": request.get("udid"), "pid": os.getpid()
            }})

        def ignore_term(signum, frame):
            Path("term").touch()

        def stall():
            while not Path("allow-late-write").exists():
                time.sleep(0.01)
            Path("late-write").touch()

        for line in sys.stdin:
            request = json.loads(line)
            mode = request.get("udid")
            assert type(request["deadline_ms"]) is int

            if request["cmd"] == "shutdown":
                attempted = Path("attempted-udid")
                if mode == "die-before-clear" and not attempted.exists():
                    attempted.write_text(mode)
                    os._exit(9)
                attempted.write_text(mode or "")
                if mode == "cannot-clear":
                    send({"id": request["id"], "ok": False, "error": {
                        "code": "device_disconnected", "message": "The test phone disconnected."
                    }})
                else:
                    if mode == "slow-clear":
                        assert 5_400 < request["deadline_ms"] - time.time_ns() // 1_000_000 <= 6_600
                        time.sleep(5.1)
                    Path("cleared-udid").write_text(mode or "")
                    send({"id": request["id"], "ok": True, "data": {}})
                break
            elif request["cmd"] == "bind_route_location":
                if mode == "revocable-bind":
                    Path("bind-frame-seen").touch()
                send({"id": request["id"], "ok": True, "data": {"usb_device_id": 7}})
            elif mode == "pause-reader":
                echo(request)
                deadline = time.monotonic() + 6
                while not Path("resume-reading").exists() and time.monotonic() < deadline:
                    time.sleep(0.005)
            elif request["cmd"] == "set_route_location" and mode == "revocable":
                Path("route-frame-seen").touch()
                echo(request)
            elif mode == "die-now":
                os._exit(9)
            elif mode in {"first", "second"}:
                assert 0 < request["deadline_ms"] - time.time_ns() // 1_000_000 <= 60_100
                paired_requests.append(request)
                if len(paired_requests) == 2:
                    echo({"id": -1, "udid": "unsolicited reply"})
                    for item in reversed(paired_requests):
                        echo(item)
            elif request["cmd"] == "set_route_location" and mode in {"fence-applied", "fence-discarded", "fence-id-only", "fence-inconsistent", "fence-after-error"}:
                assert request["usb_device_id"] == 7
                route_write = request
                if mode == "fence-after-error":
                    send({"id": request["id"], "ok": False, "error": {
                        "code": "timed_out", "message": "The test write failed."
                    }})
            elif request["cmd"] == "fence_location_writes":
                if mode in {"fence-applied", "fence-inconsistent"}:
                    echo(route_write)
                applied = route_write["id"] if mode in {"fence-applied", "fence-id-only", "fence-after-error"} else None
                if block_reply:
                    Path("fence-seen").touch()
                    stall()
                send({"id": request["id"], "ok": True, "data": {
                    "location_uncertain": False, "last_applied_request_id": applied
                }})
            elif mode in {"block-reader", "block-reply"}:
                signal.signal(signal.SIGTERM, ignore_term)
                echo(request)
                if mode == "block-reader":
                    stall()
                else:
                    block_reply = True
            elif mode == "held":
                pass
            elif mode == "silent":
                silent_request = request
            elif mode in {"die", "waiting"}:
                exit_requests.append(request)
                if len(exit_requests) == 2:
                    os._exit(9)
            elif mode == "events":
                print("Fake helper diagnostic", file=sys.stderr, flush=True)
                send({"event": "session_lost", "id": request["id"], "udid": mode, "reason": "Cable disconnected."})
                for fraction in [None, 0.5]:
                    send({"event": "progress", "id": request["id"], "fraction": fraction})
                send({"id": request["id"], "ok": True, "data": {}})
            elif mode == "malformed":
                print("not-json", flush=True)
                echo(request)
            elif mode == "bad-payload":
                send({"id": request["id"], "ok": True, "data": {"id": "invalid"}})
            elif mode == "fragment":
                send({"id": request["id"], "ok": True, "data": {
                    "id": request["id"], "udid": mode, "pid": os.getpid()
                }}, end="")
                os._exit(0)
            else:
                if silent_request is not None:
                    echo(silent_request)
                    silent_request = None
                echo(request)

        Path("saw-stdin-eof").touch()
        """#
}
