import Darwin
import Foundation
import os

struct RouteWriteNotSent: Error {}

final class RouteDeliveryToken: Sendable {
    private enum State { case pending, started, revoked }
    private let state = OSAllocatedUnfairLock(initialState: State.pending)

    var isRevoked: Bool { state.withLock { $0 == .revoked } }
    var hasStartedFrame: Bool { state.withLock { $0 == .started } }

    func revoke() {
        state.withLock { if $0 == .pending { $0 = .revoked } }
    }

    /// Keep revocation and the first nonblocking write in the same critical section.
    func startFrame(_ write: () -> Int) -> Int? {
        state.withLockUnchecked { state in
            guard state != .revoked else { return nil }
            let count = write()
            if count > 0 { state = .started }
            return count
        }
    }
}

/// All writes and the final close are serialized on a private queue.
final class EngineWriter: Sendable {
    private let input: FileHandle
    private let queue = DispatchQueue(label: "parrot.engine.stdin")
    private let slots = DispatchSemaphore(value: 32)
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    init(input: FileHandle) throws {
        self.input = input
        let fd = input.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1,
              fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1,
              fcntl(fd, F_SETNOSIGPIPE, 1) != -1
        else { throw EngineClientError.stopped }
    }

    func enqueue(
        _ data: Data,
        deadline: ContinuousClock.Instant?,
        deliveryToken: RouteDeliveryToken? = nil,
        completion: @escaping @Sendable (WriteOutcome) -> Void
    ) -> Bool {
        // Fences have no writer deadline or slot limit. Keeping them in wire order
        // ensures every earlier frame is covered by the helper's invalidation.
        if deadline != nil, slots.wait(timeout: .now()) != .success { return false }
        queue.async {
            defer { if deadline != nil { self.slots.signal() } }
            let result = self.write(data, deadline: deadline, deliveryToken: deliveryToken)
            if case .failed = result { self.close() }
            completion(result)
        }
        return true
    }

    func close() {
        let shouldClose = stopped.withLock { stopped in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        if shouldClose {
            queue.async { ParrotLog.optional(.engine, "EngineWriter.close", operation: { try self.input.close() }) }
        }
    }

    enum WriteOutcome: Sendable {
        case sent, notSent, expired, failed
    }

    private func write(
        _ data: Data, deadline: ContinuousClock.Instant?, deliveryToken: RouteDeliveryToken?
    ) -> WriteOutcome {
        let descriptor = input.fileDescriptor
        return data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return .failed }
            var offset = 0
            while offset < bytes.count {
                if stopped.withLock({ $0 }) { return .failed }
                if let deadline, ContinuousClock.now >= deadline {
                    // A partial frame cannot be abandoned while keeping the stream in use.
                    return offset == 0 ? .expired : .failed
                }

                var writeError: Int32 = 0
                let write = {
                    let count = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                    if count < 0 { writeError = errno }
                    return count
                }
                let written: Int
                if offset == 0, let deliveryToken {
                    guard let count = deliveryToken.startFrame(write) else { return .notSent }
                    written = count
                } else {
                    written = write()
                }
                if written > 0 {
                    offset += written
                    continue
                }
                if written == -1 && writeError == EINTR { continue }
                guard written == -1 && writeError == EAGAIN else { return .failed }

                // Poll in short intervals so shutdown can reclaim even a full pipe.
                var writable = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                if Darwin.poll(&writable, 1, 20) == -1 && errno != EINTR { return .failed }
            }
            return .sent
        }
    }
}
