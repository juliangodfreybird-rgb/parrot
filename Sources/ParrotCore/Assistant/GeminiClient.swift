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

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 30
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

        let hasZeroLimit = (error?["message"] as? String)?
            .range(of: #"(?i)\blimit\s*:\s*0\b(?!\.\d)"#, options: .regularExpression) != nil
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
        } else if quotas.contains(where: { $0.contains("perday") }) {
            kind = .perDay
        } else if quotas.contains(where: { $0.contains("perminute") }) || retryDelay.map({ $0 <= 45 }) == true {
            kind = .perMinute
        } else {
            kind = .unknown
        }
    }
}

@MainActor
public struct GeminiClient {
    public nonisolated static let fallbackModel = "gemini-2.5-flash"
    private static let preferredModels = [fallbackModel, "gemini-2.5-flash-lite", "gemini-2.0-flash", "gemini-2.0-flash-lite"]
    private let transport: any GeminiTransport
    private let now: () -> ContinuousClock.Instant
    private let sleep: (Duration) async throws -> Void
    private static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta")!
    private static let modelsURL = endpoint.appending(path: "models")
        .appending(queryItems: [URLQueryItem(name: "pageSize", value: "1000")])
    private static let maxToolRounds = 8
    private static let maxQuotaWaits = 3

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
        }
    }

    static func pickModel(_ models: [[String: Any]]) -> String {
        orderedModels(models).first ?? fallbackModel
    }

    private static func orderedModels(_ models: [[String: Any]]) -> [String] {
        let candidates = Set(models.compactMap { model -> String? in
            guard let path = model["name"] as? String, path.hasPrefix("models/"),
                  let methods = model["supportedGenerationMethods"] as? [String],
                  methods.contains("generateContent") else { return nil }
            let id = String(path.dropFirst("models/".count))
            guard validModelID(id), id.hasPrefix("gemini-"), id.contains("-flash"),
                  !["image", "audio", "tts", "live", "preview", "-exp", "latest"].contains(where: id.contains) else {
                return nil
            }
            return id
        })
        return preferredModels.filter(candidates.contains) + candidates.subtracting(preferredModels).sorted {
            $0.compare($1, options: [.numeric, .literal]) == .orderedDescending
        }
    }

    private static func validModelID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }
    }

    /// The transcript, including Gemini's opaque thought signatures, lives only in this call.
    public func ask(_ prompt: String, key: String, model: String, tools: AssistantTools,
                    onModelChange: (String) -> Void = { _ in }) async throws -> String {
        guard !key.isEmpty else { throw GeminiError.key }
        guard !prompt.contains(key) else { throw GeminiError.keyInMessage }
        var id = Self.validModelID(model) ? model : Self.fallbackModel
        guard !id.contains(key) else { throw GeminiError.key }
        var lastWorkingModel = model
        var fallbackModels: [String]?
        var quotaWaits = 0
        var lastRequestStart: ContinuousClock.Instant?
        var contents: [[String: Any]] = [["role": "user", "parts": [["text": prompt]]]]

        func pacedRequest(_ url: URL, body: [String: Any]? = nil) async throws -> [String: Any] {
            if let lastRequestStart {
                let remaining = now().duration(to: lastRequestStart.advanced(by: .seconds(1)))
                if remaining > .zero { try await sleep(remaining) }
            }
            lastRequestStart = now()
            return try await request(url, key: key, body: body, prompt: prompt)
        }

        var round = 0
        while true {
            let url = Self.endpoint.appending(path: "models/\(id):generateContent")
            let response: [String: Any]
            do {
                response = try await pacedRequest(url, body: [
                    "systemInstruction": ["parts": [["text": Self.systemPrompt]]],
                    "contents": contents,
                    "tools": [["functionDeclarations": AssistantTools.declarations]]
                ])
            } catch let quota as GeminiQuotaFailure {
                switch quota.kind {
                case .noFreeQuota:
                    if fallbackModels == nil {
                        do {
                            let result = try await pacedRequest(Self.modelsURL)
                            fallbackModels = Self.orderedModels(result["models"] as? [[String: Any]] ?? [])
                                .filter { $0 != id && !$0.contains(key) }
                        } catch let listQuota as GeminiQuotaFailure {
                            throw listQuota.userError
                        }
                    }
                    guard let next = fallbackModels?.first else { throw quota.userError }
                    fallbackModels?.removeFirst()
                    id = next
                case .perMinute where quotaWaits < Self.maxQuotaWaits:
                    quotaWaits += 1
                    try await sleep(.seconds(quota.retryDelay ?? 60))
                default:
                    throw quota.userError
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
                try Task.checkCancellation()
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
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            if let body {
                request.httpMethod = "POST"
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, status) = try await transport.send(request)
            try Task.checkCancellation()
            let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            switch status {
            case 200..<300:
                guard let payload else { throw GeminiError.response }
                return payload
            case 401, 403: throw GeminiError.key
            case 429:
                let quota = GeminiQuotaFailure(payload?["error"] as? [String: Any])
                let safeIDs = quota.quotaIDs.filter { id in
                    !id.contains(key) && !(prompt.map { id.contains($0) } ?? false)
                }
                ParrotLog.geminiQuota(quota.kind.rawValue, quotaIDs: safeIDs, retryDelay: quota.retryDelay)
                throw quota
            case 400:
                let error = payload?["error"] as? [String: Any]
                let details = error?["details"] as? [[String: Any]]
                if details?.contains(where: { ($0["reason"] as? String)?.hasPrefix("API_KEY_") == true }) == true {
                    throw GeminiError.key
                }
                throw GeminiError.rejected
            case 500...599: throw GeminiError.network
            default: throw GeminiError.rejected
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let quota = error as? GeminiQuotaFailure { throw quota }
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
