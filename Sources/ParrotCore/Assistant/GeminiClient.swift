import Foundation

public protocol GeminiTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

public struct GeminiURLTransport: GeminiTransport {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    fileprivate static let requestTimeout: TimeInterval = 60

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = GeminiURLTransport.requestTimeout
        config.timeoutIntervalForResource = GeminiURLTransport.requestTimeout
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    public init() {}

    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GeminiError.response }
        return (data, http.statusCode)
    }
}

public enum GeminiError: String, LocalizedError, Sendable {
    case key, quota, dailyQuota, network, timeout, response, rejected, toolLimit, keyInMessage

    public var errorDescription: String? {
        switch self {
        case .key: "Gemini rejected the API key. Check it in Google AI Studio and try again."
        case .quota: "Gemini's free limit is used up for now — try again later"
        case .dailyQuota: "Gemini's free daily limit is used up — it resets at midnight Pacific time."
        case .network: "Couldn’t connect to Gemini. Check your internet connection and try again."
        case .timeout: "Gemini took too long to respond. Try again."
        case .response: "Gemini returned an unreadable or empty response. Try again."
        case .rejected: "Gemini couldn’t process this request. Try again."
        case .toolLimit: "Gemini reached its setup limit. Try a shorter request."
        case .keyInMessage: "Remove the API key from your message and try again."
        }
    }
}

private struct GeminiQuotaFailure: Error {
    enum Kind: String {
        case noFreeQuota, perMinute, perDay, unknown
    }

    let kind: Kind
    let quotaIDs: [String]
    let retryDelay: Double?

    var userError: GeminiError { kind == .perDay ? .dailyQuota : .quota }

    init(_ error: [String: Any]?) {
        let details = error?["details"] as? [[String: Any]] ?? []
        let violations = details.filter { $0["@type"] as? String == "type.googleapis.com/google.rpc.QuotaFailure" }
            .flatMap { $0["violations"] as? [[String: Any]] ?? [] }
        quotaIDs = violations.compactMap { $0["quotaId"] as? String }
        retryDelay = details.first { $0["@type"] as? String == "type.googleapis.com/google.rpc.RetryInfo" }
            .flatMap { detail in
                guard let delay = detail["retryDelay"] as? String, delay.hasSuffix("s"),
                      let seconds = Double(delay.dropLast()), (0...315_576_000_000).contains(seconds) else {
                    return nil
                }
                return seconds
            }

        let message = error?["message"] as? String ?? ""
        let hasZeroLimit = message.range(of: #"(?i)\blimit\s*:\s*0\b(?!\.\d)"#, options: .regularExpression) != nil
        let hasZeroFreeTierViolation = violations.contains { violation in
            guard (violation["quotaId"] as? String)?.localizedCaseInsensitiveContains("FreeTier") == true else {
                return false
            }
            return ["quotaValue", "limit"].contains { field in
                guard let value = violation[field] else { return false }
                return String(describing: value) == "0"
            }
        }
        let quotas = (quotaIDs + violations.compactMap { $0["quotaMetric"] as? String }).map {
            $0.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
        }
        if hasZeroLimit || hasZeroFreeTierViolation {
            kind = .noFreeQuota
        } else if quotas.contains(where: { $0.contains("perday") })
            || message.range(of: #"(?i)\bper\s+day\b"#, options: .regularExpression) != nil {
            kind = .perDay
        } else if quotas.contains(where: { $0.contains("perminute") }) || retryDelay.map({ $0 <= 45 }) == true {
            kind = .perMinute
        } else {
            kind = .unknown
        }
    }
}

private struct GeminiThinkingRejected: Error {}

private struct GeminiModelUnavailable: Error {
    let suggestedModel: String?

    init?(status: Int, error: [String: Any]?) {
        let message = error?["message"] as? String ?? ""
        let unavailable = #"(?i)\b(?:unsupported|not supported|does not support|unavailable|not available|no longer available|not found)\b"#
        let describesUnavailability = message.range(of: unavailable, options: .regularExpression) != nil
        switch status {
        case 404 where error?["status"] as? String == "NOT_FOUND" || describesUnavailability:
            break
        case 400 where describesUnavailability
            && message.range(of: #"(?i)\bmodels?\b"#, options: .regularExpression) != nil:
            break
        default:
            return nil
        }

        let suggestion = #"(?i)\buse\s+[`'"]?models/[a-z0-9]+(?:[.-][a-z0-9]+)*(?=$|[\s`'",;!?)]|\.(?:\s|$))"#
        suggestedModel = status == 404
            ? message.range(of: suggestion, options: .regularExpression)
                .flatMap { message[$0].split(separator: "/").last.map(String.init) }
            : nil
    }
}

@MainActor
public struct GeminiClient {
    public nonisolated static let fallbackModel = "gemini-flash-lite-latest"
    private static let flashAlias = "gemini-flash-latest"
    private let transport: any GeminiTransport
    private let now: () -> ContinuousClock.Instant
    private let sleep: (Duration) async throws -> Void
    private static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta")!
    private static let modelsURL = endpoint.appending(path: "models")
        .appending(queryItems: [URLQueryItem(name: "pageSize", value: "1000")])
    private static let maxToolRounds = 8
    private static let maxQuotaWaits = 3
    private static let questionTimeout: Duration = .seconds(180)

    public init(transport: any GeminiTransport = GeminiURLTransport(),
                now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
                sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.transport = transport
        self.now = now
        self.sleep = sleep
    }

    /// One inexpensive request on key setup. The model identifier is stored separately from the key.
    public func validateKey(_ key: String) async throws -> String {
        do {
            let result = try await request(Self.modelsURL, key: key)
            let model = Self.pickModel(result["models"] as? [[String: Any]] ?? [])
            guard !model.contains(key) else { throw GeminiError.key }
            return model
        } catch let quota as GeminiQuotaFailure {
            throw quota.userError
        } catch is GeminiModelUnavailable {
            throw GeminiError.rejected
        }
    }

    static func pickModel(_ models: [[String: Any]]) -> String {
        orderedModels(eligibleModels(models)).first ?? fallbackModel
    }

    private static func eligibleModels(_ models: [[String: Any]]) -> Set<String> {
        Set(models.compactMap { model -> String? in
            guard let path = model["name"] as? String, path.hasPrefix("models/"),
                  let methods = model["supportedGenerationMethods"] as? [String],
                  methods.contains("generateContent") else { return nil }
            let id = String(path.dropFirst("models/".count))
            return isPreferredModel(id) ? id : nil
        })
    }

    private static func orderedModels(_ candidates: Set<String>) -> [String] {
        let numbered = candidates.subtracting([fallbackModel, flashAlias]).sorted {
            $0.compare($1, options: [.numeric, .literal]) == .orderedDescending
        }
        return [fallbackModel].filter(candidates.contains)
            + numbered.filter { $0.contains("-lite") }
            + [flashAlias].filter(candidates.contains)
            + numbered.filter { !$0.contains("-lite") }
    }

    private static func isPreferredModel(_ id: String) -> Bool {
        if id == fallbackModel || id == flashAlias { return true }
        return !id.hasPrefix("gemini-2.5-") && !id.hasPrefix("gemini-2.0-")
            && id.range(of: #"^gemini-[0-9]+(?:\.[0-9]+)*-flash(?:-lite)?(?:-[0-9]+)?$"#,
                        options: .regularExpression) == id.startIndex..<id.endIndex
    }

    /// The transcript, including Gemini's opaque thought signatures, lives only in this call.
    public func ask(_ prompt: String, key: String, model: String, tools: AssistantTools,
                    migrateToLite: Bool = true,
                    onModelChange: @escaping @MainActor @Sendable (String) -> Void = { _ in }) async throws -> String {
        let deadline = now().advanced(by: Self.questionTimeout)
        let answer: @MainActor @Sendable () async throws -> String = {
            try await self.answer(prompt, key: key, model: model, tools: tools, migrateToLite: migrateToLite,
                                  deadline: deadline, onModelChange: onModelChange)
        }
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await Task.sleep(until: deadline)
                throw GeminiError.timeout
            }
            group.addTask { try await answer() }
            defer { group.cancelAll() }
            guard let reply = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return reply
        }
    }

    private func answer(_ prompt: String, key: String, model: String, tools: AssistantTools,
                        migrateToLite: Bool, deadline: ContinuousClock.Instant,
                        onModelChange: (String) -> Void) async throws -> String {
        guard !key.isEmpty else { throw GeminiError.key }
        guard !prompt.contains(key) else { throw GeminiError.keyInMessage }
        let keepModel = Self.isPreferredModel(model) && (!migrateToLite || model.contains("-lite"))
        var id = keepModel ? model : Self.fallbackModel
        guard !model.contains(key), !id.contains(key) else { throw GeminiError.key }
        // Report a successful migration even if fallback returns to the stored model.
        var lastWorkingModel: String? = keepModel ? model : nil
        var fallbackModels: Set<String>?
        var unavailableModels: Set<String> = []
        var timedOutModels: Set<String> = []
        var requestedModels: Set<String> = []
        var modelsWithoutThinking: Set<String> = []
        var hitDailyQuota = false
        var quotaWaits = 0
        var lastRequestStart: ContinuousClock.Instant?
        var contents: [[String: Any]] = [["role": "user", "parts": [["text": prompt]]]]

        func checkDeadline() throws {
            try Task.checkCancellation()
            guard now() < deadline else { throw GeminiError.timeout }
        }

        func wait(_ delay: Duration) async throws {
            try Task.checkCancellation()
            guard delay < now().duration(to: deadline) else { throw GeminiError.timeout }
            try await sleep(delay)
        }

        func pacedRequest(_ url: URL, body: [String: Any]? = nil) async throws -> [String: Any] {
            if let lastRequestStart {
                let remaining = now().duration(to: lastRequestStart.advanced(by: .seconds(1)))
                if remaining > .zero { try await wait(remaining) }
            }
            try checkDeadline()
            lastRequestStart = now()
            let response = try await request(url, key: key, body: body, prompt: prompt)
            try checkDeadline()
            return response
        }

        func nextModel(after unavailable: String, suggested: String? = nil,
                       failure: GeminiError) async throws -> String {
            unavailableModels.insert(unavailable)
            if fallbackModels == nil {
                do {
                    let result = try await pacedRequest(Self.modelsURL)
                    fallbackModels = Self.eligibleModels(result["models"] as? [[String: Any]] ?? [])
                } catch is GeminiQuotaFailure {
                    throw GeminiError.quota
                } catch is GeminiModelUnavailable {
                    throw GeminiError.rejected
                }
            }
            if let suggested, Self.isPreferredModel(suggested) {
                fallbackModels?.insert(suggested)
            }
            guard let next = Self.orderedModels(fallbackModels ?? []).first(where: {
                !unavailableModels.contains($0) && !$0.contains(key)
            }) else { throw hitDailyQuota ? GeminiError.dailyQuota : failure }
            return next
        }

        var round = 0
        while true {
            let url = Self.endpoint.appending(path: "models/\(id):generateContent")
            let firstRequest = requestedModels.insert(id).inserted
            var body: [String: Any] = [
                "systemInstruction": ["parts": [["text": Self.systemPrompt]]],
                "contents": contents,
                "tools": [["functionDeclarations": AssistantTools.declarations]]
            ]
            if !modelsWithoutThinking.contains(id) {
                body["generationConfig"] = ["thinkingConfig": ["thinkingLevel": "low"]]
            }
            let response: [String: Any]
            do {
                response = try await pacedRequest(url, body: body)
            } catch is GeminiThinkingRejected {
                guard firstRequest else { throw GeminiError.rejected }
                modelsWithoutThinking.insert(id)
                continue
            } catch let unavailable as GeminiModelUnavailable {
                id = try await nextModel(after: id, suggested: unavailable.suggestedModel, failure: .rejected)
                continue
            } catch let quota as GeminiQuotaFailure {
                switch quota.kind {
                case .noFreeQuota, .perDay:
                    hitDailyQuota = hitDailyQuota || quota.kind == .perDay
                    id = try await nextModel(after: id, failure: quota.userError)
                case .perMinute where quotaWaits < Self.maxQuotaWaits:
                    quotaWaits += 1
                    try await wait(.seconds(quota.retryDelay ?? 60))
                default:
                    throw quota.userError
                }
                continue
            } catch GeminiError.timeout {
                try checkDeadline()
                if !timedOutModels.insert(id).inserted {
                    id = try await nextModel(after: id, failure: .timeout)
                }
                continue
            }
            guard let content = (response["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else { throw GeminiError.response }
            guard !Self.containsKey(content, key: key) else { throw GeminiError.response }
            if id != lastWorkingModel {
                onModelChange(id)
                lastWorkingModel = id
            }
            let calls = parts.compactMap { $0["functionCall"] as? [String: Any] }
            if calls.isEmpty {
                let reply = parts.filter { $0["thought"] as? Bool != true }
                    .compactMap { $0["text"] as? String }.joined(separator: " ")
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !reply.isEmpty else { throw GeminiError.response }
                return reply
            }
            guard round < Self.maxToolRounds, calls.count <= 12 else { throw GeminiError.toolLimit }
            contents.append(content)
            var replies = [[String: Any]]()
            for call in calls {
                try checkDeadline()
                guard let name = call["name"] as? String else { throw GeminiError.response }
                let result = await tools.call(name, arguments: call["args"] as? [String: Any] ?? [:])
                let safeResult = Self.containsKey(result, key: key)
                    ? ["error": "Parrot couldn’t share that tool result."] : result
                var reply: [String: Any] = ["name": name, "response": safeResult]
                if let id = call["id"] as? String { reply["id"] = id }
                replies.append(["functionResponse": reply])
            }
            contents.append(["role": "user", "parts": replies])
            round += 1
        }
    }

    private static func containsKey(_ value: Any, key: String) -> Bool {
        switch value {
        case let text as String: text.contains(key)
        case let object as [String: Any]:
            object.contains { $0.key.contains(key) || containsKey($0.value, key: key) }
        case let array as [Any]: array.contains { containsKey($0, key: key) }
        default: false
        }
    }

    private func request(_ url: URL, key: String, body: [String: Any]? = nil,
                         prompt: String? = nil) async throws -> [String: Any] {
        ParrotLog.write(.network, "Gemini request started")
        defer { ParrotLog.write(.network, "Gemini request ended") }
        do {
            try Task.checkCancellation()
            guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw GeminiError.key }
            var request = URLRequest(url: url, timeoutInterval: GeminiURLTransport.requestTimeout)
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            if let body {
                request.httpMethod = "POST"
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, status) = try await transport.send(request)
            try Task.checkCancellation()
            let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let error = payload?["error"] as? [String: Any]
            switch status {
            case 200..<300:
                guard let payload else { throw GeminiError.response }
                return payload
            case 401, 403: throw GeminiError.key
            case 429:
                let quota = GeminiQuotaFailure(error)
                let safeIDs = quota.quotaIDs.filter { id in
                    !id.contains(key) && !(prompt.map { id.contains($0) } ?? false)
                }
                ParrotLog.geminiQuota(quota.kind.rawValue, quotaIDs: safeIDs, retryDelay: quota.retryDelay)
                throw quota
            case 400, 404:
                let details = error?["details"] as? [[String: Any]]
                if status == 400,
                   details?.contains(where: { ($0["reason"] as? String)?.hasPrefix("API_KEY_") == true }) == true {
                    throw GeminiError.key
                }
                if status == 400, body != nil, let message = error?["message"] as? String,
                   message.range(of: #"(?i)thinking|\binvalid[\s_]+argument\b"#, options: .regularExpression) != nil {
                    throw GeminiThinkingRejected()
                }
                if let unavailable = GeminiModelUnavailable(status: status, error: error) { throw unavailable }
                throw GeminiError.rejected
            case 500...599: throw GeminiError.network
            default: throw GeminiError.rejected
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if error is GeminiQuotaFailure || error is GeminiModelUnavailable || error is GeminiThinkingRejected {
                throw error
            }
            let failure = (error as? GeminiError) ?? ((error as? URLError)?.code == .timedOut ? .timeout : .network)
            ParrotLog.write(.network, "Gemini request failed (\(failure.rawValue))", level: .error)
            throw failure
        }
    }

    private static let systemPrompt = """
    You are Parrot’s iPhone setup assistant. Parrot can prepare Teleport destinations, Routes,
    Town or Park Wanders, and House outlines. The user controls playback. Use tools to prepare
    the requested setup. Use only places returned by tools, including their IDs, names and known
    hours. Never invent places, hours, coordinates, corners or paths. Use separate lookups to
    resolve places, and use the map center by default for nearby searches. For House, find a
    mapped outline or use a saved House. Look up saved data only when needed. Newly created saves
    are the only ones you can delete. Review tool errors before claiming success. For multi-part
    outings propose a plan with durations. Reply in one short sentence. Ask one short clarifying
    question only when necessary to choose a setup.
    """
}
