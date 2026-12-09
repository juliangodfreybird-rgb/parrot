import Foundation
import os

/// A data task validates headers before passing any body bytes to the inflater. The
/// serial session delegate queue owns parsing and error state until the task completes.
final class TowerArchiveDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Transfer {
        var task: URLSessionDataTask?
        var continuation: CheckedContinuation<Void, any Error>?
        var cancelled = false
    }

    private static let archiveTypes: Set<String> = [
        "application/gzip", "application/x-gzip", "application/octet-stream", "application/x-download",
        "application/download", "application/x-compressed"
    ]
    private static let diagnosticLimit = 4_096
    private static let redirectHosts: Set<String> = ["opencellid.org"]
    private static let serverError = ParrotError(code: "tower_server_error", message:
        "OpenCelliD couldn't provide the tower file right now. Try again later.")

    private let transfer = OSAllocatedUnfairLock(initialState: Transfer())
    private let export: TowerExport
    private let mcc: Int
    private let token: String
    private let progress: @Sendable (Double?) -> Void
    private var redirects = 0
    private var expectedBytes: Int64 = -1
    private var receivedBytes = 0
    private var parser: TowerArchiveParser?
    private var diagnostic = Data()
    private var failure: (any Error)?

    init(export: TowerExport, mcc: Int, token: String, progress: @escaping @Sendable (Double?) -> Void) {
        self.export = export
        self.mcc = mcc
        self.token = token
        self.progress = progress
    }

    func run(_ request: URLRequest, configuration: URLSessionConfiguration) async throws {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                let cancelled = transfer.withLock {
                    $0.task = task
                    $0.continuation = continuation
                    return $0.cancelled
                }
                if cancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            let task = self.transfer.withLock {
                $0.cancelled = true
                return $0.task
            }
            task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let redirect = Self.redirectRequest(to: request.url, token: token, redirects: redirects) else {
            failure = OpenCellIDStore.rejectedRedirect
            completionHandler(nil)
            task.cancel()
            return
        }
        redirects += 1
        completionHandler(redirect)
    }

    static func redirectRequest(to url: URL?, token: String, redirects: Int) -> URLRequest? {
        guard redirects < 3, let url, let host = url.host?.lowercased(), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, redirectHosts.contains(host) else { return nil }

        var destination = url.absoluteString
        while true {
            guard !destination.contains(token), !hasCredentialQuery(in: destination),
                  let decoded = destination.removingPercentEncoding else { return nil }
            if decoded == destination { break }
            destination = decoded
        }

        // Rebuild the GET so URLSession's proposed headers and referrer cannot carry the token.
        return archiveRequest(to: url)
    }

    private static func hasCredentialQuery(in destination: String) -> Bool {
        guard let query = destination.firstIndex(of: "?") else { return false }
        // Decoding can reveal query delimiters inside an encoded URL or value.
        return destination[query...].split { $0 == "?" || $0 == "&" || $0 == ";" }.contains { item in
            let name = item.prefix { $0 != "=" && $0 != "#" }.lowercased()
            return name == "token" || name == "key" || name == "apikey"
        }
    }

    static func archiveRequest(to url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            try checkCancellation()
            if let failure { throw failure }
            guard let http = response as? HTTPURLResponse else { throw CellTowerIndex.invalidExport }
            switch http.statusCode {
            case 401, 403: throw OpenCellIDStore.badToken
            case 429: throw OpenCellIDStore.dailyLimit
            case 200:
                let type = http.mimeType?.lowercased() ?? ""
                if Self.archiveTypes.contains(type) {
                    let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
                    guard encoding == nil || encoding == "identity" else { throw CellTowerIndex.invalidExport }
                    expectedBytes = response.expectedContentLength
                    guard expectedBytes <= export.remainingCompressedBytes else { throw TowerExport.tooLarge }
                    parser = try TowerArchiveParser(export: export, mcc: mcc)
                } else if !["text/plain", "text/html", "application/json"].contains(type) {
                    throw CellTowerIndex.invalidExport
                }
            case 400..<500: break
            default: throw Self.serverError
            }
            completionHandler(.allow)
        } catch {
            ParrotLog.failure(.network, "TowerArchiveDownload.urlSession", error)
            failure = error
            completionHandler(.cancel)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            try checkCancellation()
            guard let parser else {
                guard data.count <= Self.diagnosticLimit - diagnostic.count else { throw Self.serverError }
                diagnostic.append(data)
                return
            }
            try export.receive(compressed: data.count)
            try parser.append(data, checkCancellation: checkCancellation)
            receivedBytes += data.count
            progress(expectedBytes > 0 ? min(1, Double(receivedBytes) / Double(expectedBytes)) : nil)
        } catch {
            ParrotLog.failure(.network, "TowerArchiveDownload.urlSession", error)
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let continuation = transfer.withLock {
            let continuation = $0.continuation
            $0.continuation = nil
            $0.task = nil
            return continuation
        }
        do {
            try checkCancellation()
            if let error = failure ?? error { throw error }
            guard let parser else { throw diagnosticError }
            try parser.finish()
            continuation?.resume()
        } catch {
            ParrotLog.failure(.network, "TowerArchiveDownload.urlSession", error)
            continuation?.resume(throwing: error)
        }
    }

    private func checkCancellation() throws {
        if transfer.withLock({ $0.cancelled }) { throw CancellationError() }
    }

    private struct ServerError: Decodable {
        let status: String
        let code: String?
        let message: String?
    }

    private var diagnosticError: ParrotError {
        if let payload = ParrotLog.optional(.network, "TowerArchiveDownload", operation: { try JSONDecoder().decode(ServerError.self, from: diagnostic) }),
           payload.status.lowercased() == "error" {
            return payload.code.flatMap { Self.recognizedError($0, structured: true) }
                ?? payload.message.flatMap { Self.recognizedError($0, structured: true) }
                ?? Self.serverError
        }
        return Self.recognizedError(String(decoding: diagnostic, as: UTF8.self), structured: false) ?? Self.serverError
    }

    private static func recognizedError(_ reason: String, structured: Bool) -> ParrotError? {
        // Only ever map to fixed local messages; the provider's text is never displayed.
        let words = reason.lowercased().split { !$0.isLetter && !$0.isNumber }
        let text = words.joined(separator: " ")
        if text.contains("rate limit") || text.contains("too many requests") || text.contains("quota") ||
            text.contains("daily") && text.contains("limit") || text.contains("limit reached") ||
            text.contains("limit exceeded") || text.contains("allowance exhausted") {
            return OpenCellIDStore.dailyLimit
        }
        if text.contains("invalid token") || text.contains("token expired") || text.contains("api key not known") ||
            text.contains("invalid api key") || text.contains("invalid key") {
            return OpenCellIDStore.badToken
        }
        // Only an explicit structured JSON "file not found" may skip an MCC. Bare statuses,
        // HTML/plain pages and free text never do; they fall through to the server error.
        if structured, text == "file not found" { return OpenCellIDStore.missingArchive }
        return nil
    }
}
