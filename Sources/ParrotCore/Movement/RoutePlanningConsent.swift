import Foundation
import os

/// Shared by the settings model and the services that send coordinates to road providers.
public final class RoutePlanningConsent: Sendable {
    private struct State {
        var allowed = false
        var generation: UInt64 = 0
    }

    struct Ticket: Sendable {
        fileprivate let consent: RoutePlanningConsent
        fileprivate let generation: UInt64

        func check() -> Bool {
            withConsent { true } ?? false
        }

        fileprivate func withConsent<Result: Sendable>(_ body: @Sendable () -> Result) -> Result? {
            consent.state.withLock { state in
                guard state.allowed, state.generation == generation else { return nil }
                return body()
            }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func setAllowed(_ allowed: Bool) {
        state.withLock { state in
            if state.allowed && !allowed { state.generation += 1 }
            state.allowed = allowed
        }
    }

    func capture() -> Ticket? {
        state.withLock { state in
            state.allowed ? Ticket(consent: self, generation: state.generation) : nil
        }
    }
}

private struct RoadRequestTask {
    var cancelled = false
    var task: URLSessionDataTask?
}

extension URLSession {
    func roadData(for request: URLRequest, ticket: RoutePlanningConsent.Ticket,
                  byteLimit: Int? = nil) async throws -> (Data, URLResponse) {
        let pending = OSAllocatedUnfairLock(initialState: RoadRequestTask())
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let submitted = pending.withLock { pending in
                    guard !pending.cancelled, !Task.isCancelled else { return false }
                    // Revocation and task submission have a single order.
                    pending.task = ticket.withConsent {
                        let task = self.dataTask(with: request)
                        task.delegate = RoadResponseReader(byteLimit: byteLimit, continuation: continuation)
                        task.resume()
                        return task
                    }
                    return pending.task != nil
                }
                if !submitted { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let task = pending.withLock { pending in
                pending.cancelled = true
                return pending.task
            }
            task?.cancel()
        }
    }
}

private final class RoadResponseReader: RejectRedirects, URLSessionDataDelegate, @unchecked Sendable {
    private typealias ResultContinuation = CheckedContinuation<(Data, URLResponse), any Error>

    private struct Response {
        var continuation: ResultContinuation?
        var headers: URLResponse?
        var body = Data()

        mutating func takeContinuation() -> ResultContinuation? {
            defer { continuation = nil }
            return continuation
        }
    }

    private let byteLimit: Int?
    private let response: OSAllocatedUnfairLock<Response>

    init(byteLimit: Int?, continuation: CheckedContinuation<(Data, URLResponse), any Error>) {
        self.byteLimit = byteLimit
        response = OSAllocatedUnfairLock(initialState: Response(continuation: continuation))
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive headers: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let declaredLength = (headers as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length")
            .flatMap(Int64.init) ?? headers.expectedContentLength
        if let byteLimit, declaredLength > Int64(byteLimit) {
            let continuation = response.withLock { $0.takeContinuation() }
            completionHandler(.cancel)
            continuation?.resume(throwing: URLError(.dataLengthExceedsMaximum))
            return
        }
        response.withLock { $0.headers = headers }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let continuation = response.withLock { response -> ResultContinuation? in
            guard response.continuation != nil else { return nil }
            if let byteLimit, data.count >= byteLimit - response.body.count {
                response.body = Data()
                return response.takeContinuation()
            }
            response.body.append(data)
            return nil
        }
        if let continuation {
            dataTask.cancel()
            continuation.resume(throwing: URLError(.dataLengthExceedsMaximum))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, headers, body) = response.withLock { response in
            let result = (response.takeContinuation(), response.headers, response.body)
            response.body = Data()
            return result
        }
        guard let continuation else { return }
        if let error {
            continuation.resume(throwing: error)
        } else if let headers {
            continuation.resume(returning: (body, headers))
        } else {
            continuation.resume(throwing: URLError(.badServerResponse))
        }
    }
}
