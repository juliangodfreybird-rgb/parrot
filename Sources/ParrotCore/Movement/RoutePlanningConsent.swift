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
    func roadData(for request: URLRequest, ticket: RoutePlanningConsent.Ticket?,
                  isAllowed: @Sendable () -> Bool = { true }) async throws -> (Data, URLResponse) {
        let pending = OSAllocatedUnfairLock(initialState: RoadRequestTask())
        return try await withTaskCancellationHandler {
            guard !Task.isCancelled, isAllowed() else { throw CancellationError() }
            return try await withCheckedThrowingContinuation { continuation in
                let submitted = pending.withLock { pending in
                    guard !pending.cancelled, !Task.isCancelled else { return false }
                    let submit: @Sendable () -> URLSessionDataTask = {
                        let task = self.dataTask(with: request) { data, response, error in
                            if let error {
                                continuation.resume(throwing: error)
                            } else if let data, let response {
                                continuation.resume(returning: (data, response))
                            } else {
                                continuation.resume(throwing: URLError(.badServerResponse))
                            }
                        }
                        task.delegate = RejectRedirects()
                        task.resume()
                        return task
                    }
                    // Hold the consent lock through resume so revocation and submission have a single order.
                    if let ticket {
                        pending.task = ticket.withConsent(submit)
                    } else {
                        pending.task = submit()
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
