import Foundation

/// Shared rotation for all Overpass queries. Only long bans survive relaunch.
actor OverpassEndpoints {
    static let urls = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
        "https://maps.mail.ru/osm/tools/overpass/api/interpreter",
    ].map { URL(string: $0)! }
    static let shared = OverpassEndpoints(defaults: .standard)
    static let streetBudget: Duration = .seconds(60)

    private static let banKey = "overpassEndpointBans"
    private let urls: [URL]
    private let defaults: UserDefaults?
    private var next = 0
    private var bans: [String: Date]
    private var cooldowns: [URL: Date] = [:]
    private var inFlight: Set<URL> = []

    init(urls: [URL] = OverpassEndpoints.urls, defaults: UserDefaults? = nil) {
        self.urls = urls
        self.defaults = defaults
        bans = (defaults?.dictionary(forKey: Self.banKey) as? [String: Date] ?? [:])
            .filter { $0.value > .now }
    }

    private func readyAt(_ url: URL) -> Date {
        max(cooldowns[url] ?? .distantPast, bans[url.host ?? ""] ?? .distantPast)
    }

    private func order() -> [URL] {
        let now = Date.now
        let rotated = Array(urls[next...]) + urls[..<next]
        let candidates = rotated.filter { readyAt($0) <= now && !inFlight.contains($0) }
        if let first = candidates.first, let index = urls.firstIndex(of: first) {
            next = (index + 1) % urls.count
        }
        return candidates
    }

    private func cool(_ url: URL, banned: Bool, transient: Bool) {
        if banned, let host = url.host {
            bans[host] = .now.addingTimeInterval(7 * 24 * 60 * 60)
            bans = bans.filter { $0.value > .now }
            defaults?.set(bans, forKey: Self.banKey)
        } else if transient {
            cooldowns[url] = .now.addingTimeInterval(5 * 60)
        }
    }

    typealias Transport = @Sendable (URLRequest, RoutePlanningConsent.Ticket) async throws -> (Data, URLResponse)

    func fetch<Body: Decodable & Sendable>(
        _ type: Body.Type, request: URLRequest, purpose: String, budget: Duration,
        ticket: RoutePlanningConsent.Ticket, transport: @escaping Transport
    ) async -> Body? {
        await fetchMeasured(type, request: request, purpose: purpose, budget: budget,
                            ticket: ticket, transport: transport)?.body
    }

    func fetchMeasured<Body: Decodable & Sendable>(
        _ type: Body.Type, request: URLRequest, purpose: String, budget: Duration,
        ticket: RoutePlanningConsent.Ticket, requireComplete: Bool = false,
        transport: @escaping Transport
    ) async -> (body: Body, bytes: Int)? {
        guard !Task.isCancelled, ticket.check() else { return nil }
        let deadline = ContinuousClock.now + budget
        let candidates = order()
        var previousHost: String?
        for url in candidates {
            guard !Task.isCancelled, ticket.check(), ContinuousClock.now < deadline else { return nil }
            guard readyAt(url) <= .now, inFlight.insert(url).inserted else { continue }
            defer { inFlight.remove(url) }
            let host = url.host ?? "unknown"
            if let previousHost {
                ParrotLog.write(.network, "\(purpose) switching from host=\(previousHost) to host=\(host)")
            }
            previousHost = host
            var attempt = request
            attempt.url = url
            let started = ContinuousClock.now
            let attemptDeadline = min(deadline, started + .seconds(request.timeoutInterval))
            do {
                let (data, response) = try await withThrowingTaskGroup(of: HTTPResult.self) { group in
                    group.addTask { [attempt] in try await transport(attempt, ticket) }
                    group.addTask {
                        while !Task.isCancelled, ticket.check(), ContinuousClock.now < attemptDeadline {
                            try await ContinuousClock().sleep(until: min(attemptDeadline, .now + .milliseconds(100)))
                        }
                        try Task.checkCancellation()
                        if !ticket.check() { throw CancellationError() }
                        throw URLError(.timedOut)
                    }
                    defer { group.cancelAll() }
                    return try await group.next()!
                }
                let status = (response as? HTTPURLResponse)?.statusCode
                let httpOK = status.map { (200..<300).contains($0) } ?? false
                let decoder = JSONDecoder()
                let fields = try? decoder.decode(ServerFields.self, from: data)
                let invalidBodyText = fields == nil
                    ? String(decoding: data.prefix(1024), as: UTF8.self)
                        .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                    : ""
                let serverText = [fields?.error, fields?.remark, httpOK ? nil : fields?.message]
                    .compactMap { $0 }.joined(separator: " ") + invalidBodyText
                let reason = serverText.lowercased()
                let banned = status == 403 || reason.contains("banned")
                let timeout = reason.contains("timeout") || reason.contains("timed out")
                let runtimeError = ["runtime error", "out of memory"].contains { reason.contains($0) }
                let body = if httpOK, !banned, fields?.error == nil, !timeout, !runtimeError,
                              !requireComplete || fields?.remark == nil {
                    try? decoder.decode(type, from: data)
                } else {
                    nil as Body?
                }
                cool(url, banned: banned, transient: status == 429 || timeout || (status ?? 0) >= 500)
                let outcome = banned ? "permanently banned" : body == nil ? "failed" : "succeeded"
                ParrotLog.write(.network, "\(purpose) \(outcome) host=\(host) status=\(status.map(String.init) ?? "non-HTTP") duration=\(started.duration(to: .now)) bytes=\(data.count)",
                                level: body == nil ? .error : .info)
                guard !Task.isCancelled, ticket.check(), ContinuousClock.now < deadline else { return nil }
                if let body { return (body, data.count) }
            } catch {
                let code = (error as? URLError)?.code
                cool(url, banned: false, transient: code == .timedOut)
                ParrotLog.failure(.network, "\(purpose) host=\(host) status=none duration=\(started.duration(to: .now)) bytes=0", error)
                if requireComplete, code == .dataLengthExceedsMaximum { return nil }
            }
        }
        return nil
    }

    private typealias HTTPResult = (Data, URLResponse)

    private struct ServerFields: Decodable {
        let error: String?
        let remark: String?
        let message: String?

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            error = fields.contains(.error)
                ? (try? fields.decode(String.self, forKey: .error))
                    ?? (try? fields.decode(Message.self, forKey: .error))?.message ?? "Overpass reported an error"
                : nil
            remark = fields.contains(.remark)
                ? (try? fields.decode(String.self, forKey: .remark)) ?? "Overpass reported a remark"
                : nil
            message = try? fields.decode(String.self, forKey: .message)
        }

        private enum CodingKeys: String, CodingKey { case error, remark, message }
        private struct Message: Decodable { let message: String? }
    }
}
