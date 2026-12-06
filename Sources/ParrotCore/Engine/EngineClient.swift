import Darwin
import Foundation

public enum EngineClientError: LocalizedError, Sendable {
    case couldNotStart(String)
    case stopped
    case timeout(EngineCommand)
    case invalidResponse
    case busy

    public var errorDescription: String? {
        switch self {
        case .couldNotStart(let path):
            "Could not start the Parrot helper. Check that the Python environment and parrot_engine.py are in \(path)."
        case .stopped:
            "The Parrot helper stopped. Try again."
        case .timeout:
            "The Parrot helper took too long to respond. Try again."
        case .invalidResponse:
            "The Parrot helper sent an invalid response. Try again."
        case .busy:
            "The Parrot helper is busy. Try again in a moment."
        }
    }
}

/// Owns the helper and pairs responses with requests from the same process.
public actor EngineClient {
    private struct Helper {
        let id: UUID
        let process: Process
        let writer: EngineWriter
    }

    private struct Retirement {
        let helperID: UUID
        let task: Task<Void, Never>
        var deadline: ContinuousClock.Instant
    }

    private struct Pending {
        let helperID: UUID
        let timer: Task<Void, Never>
        let resolve: (Data) throws -> Void
        let fail: (any Error) -> Void
        let progress: (@Sendable (Double?) -> Void)?
        let routeUDID: String?
    }

    public nonisolated let events: AsyncStream<EngineEvent>
    private let eventContinuation: AsyncStream<EngineEvent>.Continuation
    private let engineDirectory: URL
    private let log: @Sendable (String) -> Void
    private var helper: Helper?
    private var retirement: Retirement?
    private var fencedBindings: [String: Int] = [:]
    private var closed = false
    private var shutdownTask: Task<Bool, Never>?
    private var shutdownDeadline: ContinuousClock.Instant?
    private var nextID = 0
    private var pending: [Int: Pending] = [:]

    public init(
        engineDirectory: URL? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        let packageEngine = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("engine", isDirectory: true)
        let override = ProcessInfo.processInfo.environment["PARROT_ENGINE_DIR"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        self.engineDirectory = engineDirectory ?? override ?? packageEngine
        self.log = log
        (events, eventContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    deinit {
        helper?.writer.close()
        eventContinuation.finish()
    }

    /// Send a request and decode the successful payload using the caller's expected type.
    public func request<Payload: Codable & Sendable>(
        _ command: EngineCommand,
        udid: String? = nil,
        lat: Double? = nil,
        lon: Double? = nil,
        timeout: Duration? = nil,
        progress: (@Sendable (Double?) -> Void)? = nil
    ) async throws -> Payload {
        let deadline = ContinuousClock.now + (timeout ?? (command == .mount ? .seconds(300) : .seconds(30)))
        let (payload, _): (Payload, LocationSessionID) = try await requestWithSession(
            command, udid: udid, lat: lat, lon: lon, deadline: deadline, progress: progress
        )
        return payload
    }

    func requestWithSession<Payload: Codable & Sendable>(
        _ command: EngineCommand,
        udid: String?,
        lat: Double? = nil,
        lon: Double? = nil,
        deadline: ContinuousClock.Instant,
        progress: (@Sendable (Double?) -> Void)? = nil,
        continuing previousSession: LocationSessionID? = nil,
        binding: RouteLocationBinding? = nil,
        onSubmit: (@Sendable (LocationSessionID) -> Void)? = nil
    ) async throws -> (Payload, LocationSessionID) {
        let (seconds, attoseconds) = ContinuousClock.now.duration(to: deadline).components
        let epochMilliseconds = Date().timeIntervalSince1970 * 1_000
        let timeoutMilliseconds = Double(seconds) * 1_000 + Double(attoseconds) / 1e15
        let deadlineMs = Int64(exactly: (epochMilliseconds + timeoutMilliseconds).rounded(.up)) ?? .max
        let helper: Helper
        if let generation = binding?.session.generation ?? previousSession?.generation {
            guard let current = self.helper, current.id == generation, shutdownTask == nil,
                  previousSession == nil || previousSession?.generation == generation else {
                throw EngineClientError.stopped
            }
            helper = current
        } else {
            helper = try await startIfNeeded(command: command, deadline: deadline)
        }
        let isFence = command == .fenceLocationWrites
        // A cancelled set must either already be in the FIFO writer or never enter it.
        if !isFence { try Task.checkCancellation() }
        guard self.helper?.id == helper.id else { throw EngineClientError.stopped }
        if command == .setRouteLocation, let udid, let binding,
           let fenced = fencedBindings[udid.lowercased()], binding.session.requestID <= fenced {
            throw CancellationError()
        }
        guard isFence || pending.count < 32 else { throw EngineClientError.busy }

        nextID += 1
        let id = nextID
        let request = EngineRequest(
            id: id, cmd: command, udid: udid, lat: lat, lon: lon, deadlineMs: deadlineMs,
            previousLocationID: previousSession?.requestID,
            usbDeviceID: command == .setRouteLocation ? binding?.usbDeviceID : nil
        )
        var line = try JSONEncoder().encode(request)
        line.append(0x0A)
        guard line.count <= 16 * 1024 else {
            throw ParrotError(code: "invalid_request", message: "The request is too large. Check the iPhone identifier.")
        }
        let frame = line
        let session = LocationSessionID(generation: helper.id, requestID: id)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Payload, LocationSessionID), any Error>) in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(until: deadline, clock: .continuous) }
                    catch { return }
                    await self?.fail(id, helperID: helper.id, error: EngineClientError.timeout(command))
                }
                pending[id] = Pending(
                    helperID: helper.id,
                    timer: timer,
                    resolve: { data in
                        let reply = try JSONDecoder().decode(EngineResponse<Payload>.self, from: data)
                        guard let payload = reply.data else { throw EngineClientError.invalidResponse }
                        continuation.resume(returning: (payload, session))
                    },
                    fail: { continuation.resume(throwing: $0) },
                    progress: progress,
                    routeUDID: command == .setRouteLocation ? udid : nil
                )

                if !helper.writer.enqueue(frame, deadline: isFence ? nil : deadline, completion: { [weak self] outcome in
                    switch outcome {
                    case .sent:
                        break
                    case .expired:
                        Task { await self?.fail(id, helperID: helper.id, error: EngineClientError.timeout(command)) }
                    case .failed:
                        Task { await self?.connectionFailed(helperID: helper.id, error: .stopped) }
                    }
                }) {
                    fail(id, helperID: helper.id, error: EngineClientError.busy)
                } else {
                    onSubmit?(session)
                }
            }
        } onCancel: {
            // A submitted route write can still be acknowledged before the fence.
            if command != .setRouteLocation && !isFence {
                Task { await self.fail(id, helperID: helper.id, error: CancellationError()) }
            }
        }
    }

    func fenceLocationWrites(
        udid: String, binding: RouteLocationBinding, deadline: ContinuousClock.Instant = .now + .seconds(3)
    ) async -> LocationWriteFence {
        let helperID = binding.session.generation
        if helper?.id == helperID {
            let key = udid.lowercased()
            fencedBindings[key] = max(fencedBindings[key] ?? 0, binding.session.requestID)
        }
        let result: WriteFenceResult
        let fence: LocationSessionID
        do {
            (result, fence) = try await requestWithSession(
                .fenceLocationWrites, udid: udid, deadline: deadline, binding: binding
            )
            guard ContinuousClock.now < deadline else { throw EngineClientError.timeout(.fenceLocationWrites) }
        } catch {
            connectionFailed(helperID: helperID, error: .stopped)
            if let retiring = retirement, retiring.helperID == helperID {
                retirement?.deadline = min(retiring.deadline, .now + .milliseconds(500))
                await retiring.task.value
            }
            return .locationUncertain
        }
        let discarded = pending.keys.filter { id in
            guard id < fence.requestID, let request = pending[id], request.helperID == fence.generation else {
                return false
            }
            return request.routeUDID?.caseInsensitiveCompare(udid) == .orderedSame
        }
        // Any successful set reply precedes the fence reply. Queued writes may
        // still be behind a device command, but the helper has invalidated them.
        for id in discarded {
            fail(id, helperID: fence.generation, error: CancellationError())
        }
        return result.locationUncertain ? .locationUncertain : .settled
    }

    /// Reserve the end of the quit deadline for the child to exit after its clear window.
    @discardableResult
    public func shutdown(
        restoring udid: String? = nil, deadline: ContinuousClock.Instant = .now + .seconds(8)
    ) async -> Bool {
        if let shutdownTask { return await shutdownTask.value }
        shutdownDeadline = deadline
        let task = Task { await finishShutdown(restoring: udid, deadline: deadline) }
        shutdownTask = task
        return await task.value
    }

    private func finishShutdown(restoring udid: String?, deadline: ContinuousClock.Instant) async -> Bool {
        for (id, request) in pending {
            fail(id, helperID: request.helperID, error: EngineClientError.stopped)
        }

        var restored = udid == nil
        if let helper = helper, !helper.process.isRunning {
            connectionFailed(helperID: helper.id, error: .stopped)
        }
        if helper != nil || udid != nil {
            restored = false
            for attempt in 0...1 {
                do {
                    let _: (EmptyResult, LocationSessionID) = try await requestWithSession(
                        .shutdown, udid: udid, deadline: deadline - .milliseconds(500)
                    )
                    restored = true
                    break
                } catch EngineClientError.stopped where attempt == 0 && udid != nil {
                    continue
                } catch {
                    diagnose(error.localizedDescription)
                    break
                }
            }
        }
        closed = true
        if let helper { retire(helper, error: .stopped, deadline: deadline) }
        eventContinuation.finish()
        // A retirement already in progress has its own deadline. It must not extend quit.
        while retirement != nil && ContinuousClock.now < deadline {
            try? await Task.sleep(until: min(deadline, .now + .milliseconds(10)), clock: .continuous)
        }
        return restored
    }

    private func startIfNeeded(
        command: EngineCommand, deadline: ContinuousClock.Instant
    ) async throws -> Helper {
        while true {
            try Task.checkCancellation()
            guard !closed, shutdownTask == nil || command == .shutdown else { throw EngineClientError.stopped }
            guard ContinuousClock.now < deadline else { throw EngineClientError.timeout(command) }
            if let helper { return helper }
            guard retirement == nil else {
                try await Task.sleep(until: min(deadline, ContinuousClock.now + .milliseconds(20)), clock: .continuous)
                continue
            }
            return try start()
        }
    }

    private func start() throws -> Helper {
        let child = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        let helperID = UUID()
        child.executableURL = engineDirectory.appendingPathComponent(".venv/bin/python")
        child.arguments = ["-u", engineDirectory.appendingPathComponent("parrot_engine.py").path]
        child.currentDirectoryURL = engineDirectory
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = stderr

        // Normally stdout EOF arrives after draining the helper's last reply. The exit callback
        // also covers an inherited descriptor that keeps stdout open after the helper dies.
        child.terminationHandler = { [weak self] _ in
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                await self?.connectionFailed(helperID: helperID, error: .stopped)
            }
        }
        let writer: EngineWriter
        do {
            writer = try EngineWriter(input: stdin.fileHandleForWriting)
            try child.run()
        } catch {
            diagnose(error.localizedDescription)
            throw EngineClientError.couldNotStart(engineDirectory.path)
        }

        let helper = Helper(id: helperID, process: child, writer: writer)
        self.helper = helper
        fencedBindings.removeAll()
        let responses = Self.lines(from: stdout.fileHandleForReading, requireNewline: true)
        Task { [weak self] in
            do {
                for try await line in responses {
                    guard let self, await self.receive(line, helperID: helperID) else { return }
                }
                await self?.connectionFailed(helperID: helperID, error: .stopped)
            } catch {
                await self?.connectionFailed(helperID: helperID, error: .invalidResponse)
            }
        }

        let diagnostics = Self.lines(from: stderr.fileHandleForReading, requireNewline: false)
        Task { [weak self] in
            do {
                for try await line in diagnostics {
                    guard let self else { return }
                    await self.diagnose(String(decoding: line, as: UTF8.self))
                }
            } catch {
                await self?.diagnose("Could not read the Parrot helper's diagnostics.")
            }
        }
        return helper
    }

    private func receive(_ line: Data, helperID: UUID) -> Bool {
        guard helper?.id == helperID else { return false }
        do {
            switch try JSONDecoder().decode(EngineMessage.self, from: line) {
            case .success(let id):
                if let request = pending[id], request.helperID == helperID {
                    try request.resolve(line)
                    pending.removeValue(forKey: id)
                    request.timer.cancel()
                }
            case .failure(let id, let error):
                fail(id, helperID: helperID, error: error)
            case .sessionLost(let udid, let requestID, let reason):
                let session = LocationSessionID(generation: helperID, requestID: requestID)
                eventContinuation.yield(.sessionLost(udid: udid, session: session, reason: reason))
            case .progress(let id, let fraction):
                if let request = pending[id], request.helperID == helperID {
                    request.progress?(fraction)
                }
            }
            return true
        } catch {
            connectionFailed(helperID: helperID, error: .invalidResponse)
            return false
        }
    }

    private func fail(_ id: Int, helperID: UUID, error: any Error) {
        guard let request = pending[id], request.helperID == helperID else { return }
        pending.removeValue(forKey: id)
        request.timer.cancel()
        request.fail(error)
    }

    private func diagnose(_ message: String) {
        log(message)
        eventContinuation.yield(.log(message))
    }

    private func connectionFailed(helperID: UUID, error: EngineClientError) {
        guard let helper, helper.id == helperID else { return }
        if shutdownTask == nil {
            eventContinuation.yield(.engineStopped(generation: helperID))
            diagnose(error.localizedDescription)
        }
        retire(helper, error: error, deadline: shutdownDeadline ?? .now + .seconds(8))
    }

    private func retire(
        _ helper: Helper, error: EngineClientError, deadline: ContinuousClock.Instant
    ) {
        self.helper = nil
        helper.writer.close()
        for id in Array(pending.keys) {
            fail(id, helperID: helper.id, error: error)
        }
        let task = Task {
            await waitForExit(helper.process)
            retirement = nil
        }
        retirement = Retirement(helperID: helper.id, task: task, deadline: deadline)
    }

    private func waitForExit(_ process: Process) async {
        var sentTerminate = false
        var sentKill = false
        while process.isRunning, let deadline = retirement?.deadline {
            let now = ContinuousClock.now
            if !sentTerminate && now >= deadline - .milliseconds(500) {
                sentTerminate = true
                process.terminate()
            } else if !sentKill && now >= deadline - .milliseconds(150) {
                sentKill = true
                Darwin.kill(process.processIdentifier, SIGKILL)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        process.waitUntilExit()
    }

    /// Frame bytes off the actor so a blocking pipe read cannot delay request handling.
    private static func lines(
        from handle: FileHandle, requireNewline: Bool
    ) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(128)) { continuation in
            DispatchQueue.global().async {
                defer { try? handle.close() }
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                let descriptor = handle.fileDescriptor
                while true {
                    let count = chunk.withUnsafeMutableBytes {
                        Darwin.read(descriptor, $0.baseAddress, $0.count)
                    }
                    if count == -1 && errno == EINTR { continue }
                    if count <= 0 {
                        if requireNewline && (count < 0 || !buffer.isEmpty) {
                            continuation.finish(throwing: EngineClientError.invalidResponse)
                        } else {
                            if !buffer.isEmpty { continuation.yield(buffer) }
                            continuation.finish()
                        }
                        return
                    }

                    buffer.append(contentsOf: chunk.prefix(count))
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let result = continuation.yield(Data(buffer[..<newline]))
                        buffer.removeSubrange(...newline)
                        if case .terminated = result { return }
                        if requireNewline, case .dropped = result {
                            continuation.finish(throwing: EngineClientError.invalidResponse)
                            return
                        }
                    }

                    if buffer.count > 1_048_576 {
                        continuation.finish(throwing: EngineClientError.invalidResponse)
                        return
                    }
                }
            }
        }
    }
}
