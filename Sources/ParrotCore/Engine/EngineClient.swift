#if os(macOS)
import Darwin
import Foundation


/// Owns the helper and pairs responses with requests from the same process.
public actor EngineClient {
    private struct Helper {
        let id: UUID
        let child: EngineChild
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
        let routeWrite: RouteWrite?
    }

    private struct RouteWrite {
        let udid: String
        let coordinate: Coordinate?
        let deliveryToken: RouteDeliveryToken?
        var acknowledged = false
    }

    public nonisolated let events: AsyncStream<EngineEvent>
    private let eventContinuation: AsyncStream<EngineEvent>.Continuation
    private let engineDirectory: URL
    private let packagedEngine: URL?
    private let log: @Sendable (String) -> Void
    private let waitForFenceDeadline: @Sendable (ContinuousClock.Instant) async throws -> Void
    private var helper: Helper?
    private var retirement: Retirement?
    private var fencedBindings: [String: Int] = [:]
    private var closed = false
    private var shutdownTask: Task<Bool, Never>?
    private var shutdownDeadline: ContinuousClock.Instant?
    private var nextID = 0
    private var pending: [Int: Pending] = [:]
    private var unconfirmedRouteWrites: [Int: RouteWrite] = [:]

    public init(
        engineDirectory: URL? = nil,
        packagedEngine: URL? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.init(engineDirectory: engineDirectory, packagedEngine: packagedEngine, log: log) { deadline in
            try await Task.sleep(until: deadline, clock: .continuous)
        }
    }

    init(
        engineDirectory: URL?, packagedEngine: URL? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in },
        waitForFenceDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void
    ) {
        #if DEBUG
        // Development only: source-tree engine, or PARROT_ENGINE_DIR.
        let packageEngine = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("engine", isDirectory: true)
        let override = ProcessInfo.processInfo.environment["PARROT_ENGINE_DIR"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        self.engineDirectory = engineDirectory ?? override ?? packageEngine
        self.packagedEngine = override == nil && engineDirectory == nil ? packagedEngine : nil
        #else
        // Release: only the bundled engine script with the installed root-owned runtime.
        // No source-tree path, no environment override, no caller-supplied directory.
        self.engineDirectory = TunnelInstallation.runtime
        self.packagedEngine = packagedEngine
        #endif
        self.log = log
        self.waitForFenceDeadline = waitForFenceDeadline
        (events, eventContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    var canDiscoverDevices: Bool {
        packagedEngine == nil || FileManager.default.isExecutableFile(atPath: TunnelInstallation.python.path)
            || FileManager.default.isExecutableFile(atPath: engineDirectory.appendingPathComponent(".venv/bin/python").path)
    }

    func resetForConnectionServiceChange() async {
        if let helper { retire(helper, error: .stopped, deadline: .now + .seconds(2)) }
        await retirement?.task.value
    }

    deinit {
        if let helper {
            helper.writer.close()
            let child = helper.child
            let deadline = ContinuousClock.now + .seconds(8)
            Task.detached { await child.finish { deadline } }
        }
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
        deliveryToken: RouteDeliveryToken? = nil,
        onSubmit: (@Sendable (LocationSessionID) -> Void)? = nil
    ) async throws -> (Payload, LocationSessionID) {
        if command != .setRouteLocation && command != .status && command != .devices {
            ParrotLog.write(.engine, "Engine command=\(command.rawValue)", level: .debug)
        }
        if deliveryToken?.isRevoked == true { throw RouteWriteNotSent() }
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
            if let deliveryToken {
                deliveryToken.revoke()
                throw RouteWriteNotSent()
            }
            throw CancellationError()
        }
        guard isFence || pending.count < 32 else { throw EngineClientError.busy }
        if command == .setRouteLocation, pending.count + unconfirmedRouteWrites.count >= 32 {
            throw EngineClientError.busy
        }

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
            throw ParrotLog.recorded(.engine, code: "invalid_request", message: "The request is too large. Check the iPhone identifier.")
        }
        let frame = line
        let session = LocationSessionID(generation: helper.id, requestID: id)
        let routeWrite: RouteWrite?
        if command == .setRouteLocation, let udid {
            let coordinate = lat.flatMap { latitude in lon.map { Coordinate(latitude: latitude, longitude: $0) } }
            routeWrite = RouteWrite(udid: udid, coordinate: coordinate, deliveryToken: deliveryToken)
        } else {
            routeWrite = nil
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Payload, LocationSessionID), any Error>) in
                let timer = Task { [weak self, waitForFenceDeadline] in
                    do {
                        if isFence {
                            try await waitForFenceDeadline(deadline)
                        } else {
                            try await Task.sleep(until: deadline, clock: .continuous)
                        }
                    }
                    catch {
                        ParrotLog.failure(.engine, "EngineClient.requestWithSession", error)
                        return
                    }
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
                    routeWrite: routeWrite
                )

                let enqueued = helper.writer.enqueue(frame, deadline: isFence ? nil : deadline,
                                                     deliveryToken: deliveryToken) { [weak self] outcome in
                    switch outcome {
                    case .sent:
                        break
                    case .notSent:
                        Task { await self?.fail(id, helperID: helper.id, error: RouteWriteNotSent()) }
                    case .expired:
                        Task { await self?.fail(id, helperID: helper.id, error: EngineClientError.timeout(command)) }
                    case .failed:
                        Task { await self?.connectionFailed(helperID: helper.id, error: .stopped) }
                    }
                }
                if enqueued {
                    onSubmit?(session)
                } else {
                    fail(id, helperID: helper.id, error: EngineClientError.busy)
                }
            }
        } onCancel: {
            deliveryToken?.revoke()
            // A submitted route write can still be acknowledged before the fence.
            if command != .setRouteLocation && !isFence {
                Task { await self.fail(id, helperID: helper.id, error: CancellationError()) }
            }
        }
    }

    func fenceLocationWrites(
        udid: String, binding: RouteLocationBinding, deadline: ContinuousClock.Instant = .now + .seconds(3)
    ) async -> LocationWriteFence {
        await reconcileLocationWrites(udid: udid, binding: binding, deadline: deadline).fence
    }

    func reconcileLocationWrites(
        udid: String, binding: RouteLocationBinding, deadline: ContinuousClock.Instant = .now + .seconds(3)
    ) async -> RouteWriteSettlement {
        let helperID = binding.session.generation
        if helper?.id == helperID {
            let key = udid.lowercased()
            fencedBindings[key] = max(fencedBindings[key] ?? 0, binding.session.requestID)
            for request in pending.values where request.helperID == helperID {
                if let write = request.routeWrite, write.udid.caseInsensitiveCompare(udid) == .orderedSame {
                    write.deliveryToken?.revoke()
                }
            }
            for write in unconfirmedRouteWrites.values where write.udid.caseInsensitiveCompare(udid) == .orderedSame {
                write.deliveryToken?.revoke()
            }
        }
        let result: WriteFenceResult
        let fence: LocationSessionID
        do {
            (result, fence) = try await requestWithSession(
                .fenceLocationWrites, udid: udid, deadline: deadline, binding: binding
            )
            guard ContinuousClock.now < deadline else { throw EngineClientError.timeout(.fenceLocationWrites) }
            guard helper?.id == helperID else { throw EngineClientError.stopped }
        } catch {
            ParrotLog.failure(.engine, "EngineClient.reconcileLocationWrites", error)
            connectionFailed(helperID: helperID, error: .stopped)
            if let retiring = retirement, retiring.helperID == helperID {
                retirement?.deadline = min(retiring.deadline, .now + .milliseconds(500))
                await retiring.task.value
            }
            return .locationUncertain
        }
        let discarded = pending.compactMap { id, request -> (Int, RouteWrite)? in
            guard id < fence.requestID, request.helperID == fence.generation,
                  let write = request.routeWrite, write.udid.caseInsensitiveCompare(udid) == .orderedSame else {
                return nil
            }
            return (id, write)
        }
        // Any successful set reply precedes the fence reply. Queued writes may
        // still be behind a device command, but the helper has invalidated them.
        var unconfirmed = Dictionary(uniqueKeysWithValues: discarded)
        for (id, _) in discarded {
            fail(id, helperID: fence.generation, error: CancellationError())
        }
        let failedIDs = unconfirmedRouteWrites.keys.filter { id in
            id < fence.requestID && unconfirmedRouteWrites[id]?.udid.caseInsensitiveCompare(udid) == .orderedSame
        }
        for id in failedIDs {
            unconfirmed[id] = unconfirmedRouteWrites.removeValue(forKey: id)
        }
        guard !result.locationUncertain else { return .locationUncertain }

        let applied = result.lastAppliedRequestID
        guard applied.map({ $0 > 0 && $0 < fence.requestID }) ?? true else { return .locationUncertain }
        if let applied, let write = unconfirmed[applied] {
            guard applied > binding.session.requestID, write.deliveryToken?.isRevoked != true,
                  let coordinate = write.coordinate,
                  !unconfirmed.contains(where: { $0.key > applied && $0.value.acknowledged }) else {
                return .locationUncertain
            }
            return .settled(AcknowledgedRouteFix(
                coordinate: coordinate, udid: write.udid,
                session: LocationSessionID(generation: helperID, requestID: applied)
            ))
        }
        // An older (or absent) applied ID proves an unconfirmed write did not take effect.
        // A newer unknown ID cannot be associated with a confirmed route coordinate.
        guard !unconfirmed.contains(where: { id, write in
            write.acknowledged || (write.deliveryToken?.isRevoked != true && applied.map { $0 > id } == true)
        })
        else { return .locationUncertain }
        return .settled(nil)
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
        if let helper, helper.child.hasExited {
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
                    ParrotLog.failure(.engine, "EngineClient.finishShutdown", error)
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
            await ParrotLog.optionalAsync(.engine, "EngineClient.finishShutdown", operation: { try await Task.sleep(until: min(deadline, .now + .milliseconds(10)), clock: .continuous) })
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
        ParrotLog.write(.engine, "Starting engine helper")
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        let helperID = UUID()
        let writer: EngineWriter
        let child: EngineChild
        let useInstalledPython = packagedEngine != nil
            && FileManager.default.isExecutableFile(atPath: TunnelInstallation.python.path)
        let script = useInstalledPython ? packagedEngine! : engineDirectory.appendingPathComponent("parrot_engine.py")
        let python = useInstalledPython ? TunnelInstallation.python.resolvingSymlinksInPath()
            : engineDirectory.appendingPathComponent(".venv/bin/python")
        do {
            writer = try EngineWriter(input: stdin.fileHandleForWriting)
            child = try EngineChild(python: python, script: script, isolated: useInstalledPython,
                                    input: stdin, output: stdout, diagnostics: stderr)
        } catch {
            ParrotLog.failure(.engine, "EngineClient.start", error)
            diagnose(error.localizedDescription)
            throw EngineClientError.couldNotStart(engineDirectory.path)
        }

        // Normally stdout EOF arrives after draining the helper's last reply. The exit
        // notification also covers a descendant keeping stdout open after the child exits.
        child.watchExit { [weak self] in
            Task {
                await ParrotLog.optionalAsync(.engine, "EngineClient.start", operation: { try await Task.sleep(for: .milliseconds(100)) })
                await self?.connectionFailed(helperID: helperID, error: .stopped)
            }
        }
        let helper = Helper(id: helperID, child: child, writer: writer)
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
                ParrotLog.failure(.engine, "EngineClient.start", error)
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
                ParrotLog.failure(.engine, "EngineClient.start", error)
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
                } else {
                    unconfirmedRouteWrites[id]?.acknowledged = true
                }
            case .failure(let id, let error):
                ParrotLog.failure(.engine, "Engine command failed", error)
                fail(id, helperID: helperID, error: error)
            case .sessionLost(let udid, let requestID, let reason):
                ParrotLog.write(.engine, "Engine location session lost", level: .warning)
                let session = LocationSessionID(generation: helperID, requestID: requestID)
                eventContinuation.yield(.sessionLost(udid: udid, session: session, reason: reason))
            case .progress(let id, let fraction):
                if let request = pending[id], request.helperID == helperID {
                    request.progress?(fraction)
                }
            }
            return true
        } catch {
            ParrotLog.failure(.engine, "EngineClient.receive", error)
            connectionFailed(helperID: helperID, error: .invalidResponse)
            return false
        }
    }

    private func fail(_ id: Int, helperID: UUID, error: any Error) {
        guard let request = pending[id], request.helperID == helperID else { return }
        pending.removeValue(forKey: id)
        request.timer.cancel()
        if let routeWrite = request.routeWrite {
            if routeWrite.deliveryToken?.isRevoked == true {
                request.fail(RouteWriteNotSent())
                return
            }
            switch error {
            case EngineClientError.timeout, is EngineFailure:
                unconfirmedRouteWrites[id] = routeWrite
            default:
                break
            }
        }
        request.fail(error)
    }

    private func diagnose(_ message: String) {
        log(message)
        eventContinuation.yield(.log(message))
    }

    private func connectionFailed(helperID: UUID, error: EngineClientError) {
        guard let helper, helper.id == helperID else { return }
        ParrotLog.failure(.engine, "Engine connection lost", error)
        if shutdownTask == nil {
            eventContinuation.yield(.engineStopped(generation: helperID))
            diagnose(error.localizedDescription)
        }
        retire(helper, error: error, deadline: shutdownDeadline ?? .now + .seconds(8))
    }

    private func retire(
        _ helper: Helper, error: EngineClientError, deadline: ContinuousClock.Instant
    ) {
        ParrotLog.failure(.engine, "Retiring engine helper", error)
        self.helper = nil
        unconfirmedRouteWrites.removeAll()
        helper.writer.close()
        for id in Array(pending.keys) {
            fail(id, helperID: helper.id, error: error)
        }
        let task = Task {
            await helper.child.finish { [weak self] in await self?.retirement?.deadline ?? deadline }
            retirement = nil
        }
        retirement = Retirement(helperID: helper.id, task: task, deadline: deadline)
    }

    /// Frame bytes off the actor so a blocking pipe read cannot delay request handling.
    private static func lines(
        from handle: FileHandle, requireNewline: Bool
    ) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(128)) { continuation in
            DispatchQueue.global().async {
                defer { ParrotLog.optional(.engine, "EngineClient.lines", operation: { try handle.close() }) }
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
#endif
