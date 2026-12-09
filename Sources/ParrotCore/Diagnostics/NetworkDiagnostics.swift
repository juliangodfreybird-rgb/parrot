import Foundation

/// Logs provider metadata at the transport boundary without recording URLs,
/// headers, request bodies or successful response bodies.
struct NetworkDiagnostics: Sendable {
    let host: String
    let purpose: String
    private let started = ContinuousClock.now

    init(_ request: URLRequest, purpose: String) {
        host = request.url?.host ?? "unknown"
        self.purpose = purpose
        ParrotLog.write(.network, "\(purpose) started host=\(host)")
    }

    private var summary: String {
        "\(purpose) host=\(host) duration=\(started.duration(to: .now))"
    }

    func received(_ data: Data, response: URLResponse) {
        let status = (response as? HTTPURLResponse)?.statusCode
        let httpFailure = status.map { !(200..<300).contains($0) } ?? true
        // Decode only diagnostic fields. Successful responses usually have
        // neither key, so avoid parsing their potentially large bodies twice.
        let inspectJSON = httpFailure || data.range(of: Self.errorKey) != nil
            || data.range(of: Self.remarkKey) != nil
        let prefix = inspectJSON
            ? String(decoding: data.prefix(4096), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        var details: [String] = []
        if inspectJSON, prefix.hasPrefix("{") {
            if let fields = ParrotLog.optional(.network, "Decode provider diagnostics", operation: {
                try JSONDecoder().decode(ServerDiagnostic.self, from: data)
            }) {
                details = [fields.error, fields.remark, httpFailure ? fields.message : nil].compactMap { $0 }
            }
        } else if httpFailure, !prefix.hasPrefix("[") {
            let text = prefix.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            if !text.isEmpty { details.append(text) }
        }
        let metadata = "\(summary) status=\(status.map(String.init) ?? "non-HTTP") bytes=\(data.count)"
        let level: ParrotLog.Level = httpFailure || !details.isEmpty ? .error : .info
        let safeDetails = details.compactMap(ParrotLog.safeMessage).joined(separator: " | ")
        ParrotLog.write(.network, safeDetails.isEmpty ? metadata : "\(metadata) server=\(safeDetails)", level: level)
    }

    private static let errorKey = Data(#""error""#.utf8)
    private static let remarkKey = Data(#""remark""#.utf8)

    func failed(_ error: any Error) {
        let reason: String
        switch (error as? URLError)?.code {
        case .timedOut: reason = " timed out"
        case .cancelled: reason = " cancelled"
        default: reason = error is CancellationError ? " cancelled" : " failed"
        }
        ParrotLog.failure(.network, summary + reason, error)
    }

    private struct ServerDiagnostic: Decodable {
        let error: String?
        let remark: String?
        let message: String?

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            error = Self.text(for: .error, in: fields)
            remark = Self.text(for: .remark, in: fields)
            message = Self.text(for: .message, in: fields)
        }

        private static func text(for key: CodingKeys, in fields: KeyedDecodingContainer<CodingKeys>) -> String? {
            guard fields.contains(key) else { return nil }
            do {
                return try fields.decodeIfPresent(String.self, forKey: key)
            } catch {
                ParrotLog.write(.network, "Provider \(key.rawValue) field is structured: \(ParrotLog.errorCode(error))",
                                level: .debug)
                if case .error = key,
                   let nested = ParrotLog.optional(.network, "Decode structured provider error", operation: {
                       try fields.decode(ErrorMessage.self, forKey: key)
                   }) {
                    return nested.message ?? "Provider reported an error"
                }
                return "Provider reported a \(key.rawValue) field"
            }
        }

        private struct ErrorMessage: Decodable { let message: String? }

        private enum CodingKeys: String, CodingKey { case error, remark, message }
    }
}
