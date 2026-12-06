import Darwin
import Foundation
import os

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
        completion: @escaping @Sendable (WriteOutcome) -> Void
    ) -> Bool {
        // Fences have no writer deadline or slot limit. Keeping them in wire order
        // ensures every earlier frame is covered by the helper's invalidation.
        if deadline != nil, slots.wait(timeout: .now()) != .success { return false }
        queue.async {
            defer { if deadline != nil { self.slots.signal() } }
            let result = self.write(data, deadline: deadline)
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
            queue.async { try? self.input.close() }
        }
    }

    enum WriteOutcome: Sendable {
        case sent, expired, failed
    }

    private func write(_ data: Data, deadline: ContinuousClock.Instant?) -> WriteOutcome {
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

                let written = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                if written == -1 && errno == EINTR { continue }
                guard written == -1 && errno == EAGAIN else { return .failed }

                // Poll in short intervals so shutdown can reclaim even a full pipe.
                var writable = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                if Darwin.poll(&writable, 1, 20) == -1 && errno != EINTR { return .failed }
            }
            return .sent
        }
    }
}
