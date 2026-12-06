import Foundation

/// idevice's adapter and streams must stay on one OS thread. Calls can block
/// while waiting for the phone, so this worker also keeps them off Swift's pool.
final class DeviceWorker: SerialExecutor {
    private final class WorkQueue: @unchecked Sendable {
        private let condition = NSCondition()
        private var pending: [@Sendable () -> Void] = []
        private var stopped = false

        func submit(_ work: @escaping @Sendable () -> Void) {
            condition.lock()
            pending.append(work)
            condition.signal()
            condition.unlock()
        }

        func stop() {
            condition.lock()
            stopped = true
            condition.signal()
            condition.unlock()
        }

        func take() -> (@Sendable () -> Void)? {
            condition.lock()
            defer { condition.unlock() }
            while pending.isEmpty && !stopped { condition.wait() }
            return pending.isEmpty ? nil : pending.removeFirst()
        }
    }

    private let queue = WorkQueue()

    init() {
        let queue = self.queue
        let thread = Thread {
            while let work = queue.take() { autoreleasepool(invoking: work) }
        }
        thread.name = "Parrot device link"
        thread.start()
    }

    deinit { queue.stop() }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedSerialExecutor()
        submit { job.runSynchronously(on: executor) }
    }

    func submit(_ work: @escaping @Sendable () -> Void) {
        queue.submit(work)
    }
}
