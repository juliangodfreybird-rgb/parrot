import Foundation
import os
import Testing
@testable import ParrotCore

@Suite struct EngineClientTests {
    @Test func matchesOutOfOrderRepliesByIDAndSendsEpochDeadlines() async throws {
        try await withHelper { client, _ in
            async let first: Echo = client.request(.ping, udid: "first", timeout: .seconds(3))
            async let second: Echo = client.request(.ping, udid: "second", timeout: .seconds(3))
            let (firstReply, secondReply) = try await (first, second)
            #expect(firstReply.udid == "first")
            #expect(secondReply.udid == "second")
            #expect(firstReply.id != secondReply.id)
            #expect(firstReply.pid == secondReply.pid)
        }
    }

    @Test func timesOutAndIgnoresALateReply() async throws {
        try await withHelper { client, _ in
            do {
                let _: Echo = try await client.request(.ping, udid: "silent", timeout: .milliseconds(500))
                Issue.record("The silent request should time out.")
            } catch EngineClientError.timeout(.ping) {
                // The timeout ends this request while the helper remains usable.
            }

            let reply: Echo = try await client.request(.ping, udid: "echo", timeout: .seconds(3))
            #expect(reply.udid == "echo")
        }
    }

    @Test func helperDeathFailsItsRequestsAndTheNextRequestRestartsIt() async throws {
        try await withHelper { client, _ in
            let initial: Echo = try await client.request(.ping, udid: "echo", timeout: .seconds(3))

            async let waiting: Bool = stops(client, udid: "waiting")
            async let dying: Bool = stops(client, udid: "die")
            let (firstStopped, secondStopped) = await (waiting, dying)
            #expect(firstStopped && secondStopped)

            let restarted: Echo = try await client.request(.ping, udid: "echo", timeout: .seconds(3))
            #expect(restarted.pid != initial.pid)
            await client.shutdown()
            let events = await recordedEvents(client)
            #expect(events.filter { $0 == .engineRestarted }.count == 1)
        }
    }

    @Test func deliversUnsolicitedEventsAndRequestProgress() async throws {
        try await withHelper { client, _ in
            let progress = OSAllocatedUnfairLock(initialState: [Double?]())
            let _: EmptyResult = try await client.request(.mount, udid: "events", timeout: .seconds(3)) { fraction in
                progress.withLock { $0.append(fraction) }
            }
            #expect(progress.withLock { $0 } == [nil, 0.5])
            await client.shutdown()
            let events = await recordedEvents(client)
            #expect(events.contains(.sessionLost(udid: "events", reason: "Cable disconnected.")))
            #expect(events.contains(.log("Fake helper diagnostic")))
        }
    }

    @Test(arguments: ["malformed", "bad-payload", "fragment"])
    func invalidLineFailsTheConnection(mode: String) async throws {
        try await withHelper { client, _ in
            let initial: Echo = try await client.request(.ping, udid: "echo", timeout: .seconds(3))
            do {
                let _: Echo = try await client.request(.ping, udid: mode, timeout: .seconds(3))
                Issue.record("The invalid frame should fail the request.")
            } catch EngineClientError.invalidResponse {
                // A valid reply on the retired connection cannot rescue the request.
            }

            let restarted: Echo = try await client.request(.ping, udid: "echo", timeout: .seconds(3))
            #expect(restarted.pid != initial.pid)
        }
    }

    @Test func shutdownWaitsForCleanupAndDoesNotRestart() async throws {
        try await withHelper { client, directory in
            let _: Echo = try await client.request(.ping, udid: "echo", timeout: .seconds(3))
            await client.shutdown()
            let marker = directory.appendingPathComponent("saw-stdin-eof")
            #expect(FileManager.default.fileExists(atPath: marker.path))
            #expect(await stops(client, udid: "echo"))
            let events = await recordedEvents(client)
            #expect(!events.contains(.engineRestarted))
        }
    }

    private struct Echo: Codable, Sendable {
        let udid: String
        let id: Int
        let pid: Int
    }

    private func stops(_ client: EngineClient, udid: String) async -> Bool {
        do {
            let _: Echo = try await client.request(.ping, udid: udid, timeout: .seconds(3))
            return false
        } catch EngineClientError.stopped {
            return true
        } catch {
            return false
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
        _ run: (EngineClient, URL) async throws -> Void
    ) async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bin = directory.appendingPathComponent(".venv/bin", isDirectory: true)
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }

        let packagePython = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("engine/.venv/bin/python")
        let python = files.isExecutableFile(atPath: packagePython.path)
            ? packagePython : URL(fileURLWithPath: "/usr/bin/python3")
        try files.createSymbolicLink(at: bin.appendingPathComponent("python"), withDestinationURL: python)
        try Self.fixture.write(to: directory.appendingPathComponent("parrot_engine.py"), atomically: true, encoding: .utf8)

        let client = EngineClient(engineDirectory: directory)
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
        import sys
        import time

        paired_requests = []
        exit_requests = []
        silent_request = None

        def send(message, end="\n"):
            print(json.dumps(message), end=end, flush=True)

        def echo(request):
            send({"id": request["id"], "ok": True, "data": {
                "id": request["id"], "udid": request.get("udid"), "pid": os.getpid()
            }})

        for line in sys.stdin:
            request = json.loads(line)
            mode = request.get("udid")
            assert type(request["deadline_ms"]) is int

            if mode in {"first", "second"}:
                assert 0 < request["deadline_ms"] - time.time_ns() // 1_000_000 <= 3_100
                paired_requests.append(request)
                if len(paired_requests) == 2:
                    echo({"id": -1, "udid": "unsolicited reply"})
                    for item in reversed(paired_requests):
                        echo(item)
            elif mode == "silent":
                silent_request = request
            elif mode in {"die", "waiting"}:
                exit_requests.append(request)
                if len(exit_requests) == 2:
                    os._exit(9)
            elif mode == "events":
                print("Fake helper diagnostic", file=sys.stderr, flush=True)
                send({"event": "session_lost", "udid": mode, "reason": "Cable disconnected."})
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
