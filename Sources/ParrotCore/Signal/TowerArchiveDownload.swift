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
    private static let redirectHosts = ["opencellid.org", "amazonaws.com", "cloudfront.net"]

    private let transfer = OSAllocatedUnfairLock(initialState: Transfer())
    private let export: TowerExport
    private let mcc: Int
    private let token: String
    private let progress: @Sendable (Double?) -> Void
    private var redirects = 0
    private var responseStatus = 200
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
        guard redirects < 3, let url, let host = url.host?.lowercased(), url.scheme == "https",
              url.user == nil, url.password == nil,
              redirectHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        let isOpenCellID = host == "opencellid.org" || host.hasSuffix(".opencellid.org")
        if !isOpenCellID {
            let destination = url.absoluteString
            guard !destination.contains(token), destination.removingPercentEncoding?.contains(token) != true else {
                return nil
            }
        }
        // Rebuild the GET so URLSession's proposed headers and referrer cannot carry the token.
        return archiveRequest(to: url)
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
            responseStatus = http.statusCode
            if responseStatus == 404 { throw OpenCellIDStore.missingArchive }
            let type = http.mimeType?.lowercased() ?? ""
            if responseStatus == 200, Self.archiveTypes.contains(type) {
                let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
                guard encoding == nil || encoding == "identity" else { throw CellTowerIndex.invalidExport }
                expectedBytes = response.expectedContentLength
                guard expectedBytes <= export.remainingCompressedBytes else { throw TowerExport.tooLarge }
                parser = try TowerArchiveParser(export: export, mcc: mcc)
            } else if responseStatus == 200 && !["text/plain", "text/html", "application/json"].contains(type) {
                throw CellTowerIndex.invalidExport
            }
            completionHandler(.allow)
        } catch {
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
                diagnostic.append(data.prefix(Self.diagnosticLimit - diagnostic.count))
                if diagnostic.count == Self.diagnosticLimit { throw diagnosticError }
                return
            }
            try export.receive(compressed: data.count)
            try parser.append(data, checkCancellation: checkCancellation)
            receivedBytes += data.count
            progress(expectedBytes > 0 ? min(1, Double(receivedBytes) / Double(expectedBytes)) : nil)
        } catch {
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
            continuation?.resume(throwing: error)
        }
    }

    private func checkCancellation() throws {
        if transfer.withLock({ $0.cancelled }) { throw CancellationError() }
    }

    private struct ServerError: Decodable {
        let status: String
        let message: String
    }

    private var diagnosticError: ParrotError {
        if responseStatus == 429 { return OpenCellIDStore.dailyLimit }
        let payload = try? JSONDecoder().decode(ServerError.self, from: diagnostic)
        let message = payload?.status.lowercased() == "error" ? payload?.message : nil
        let reason = (message ?? String(decoding: diagnostic, as: UTF8.self))
            .replacingOccurrences(of: #"(?i)https?://\S+"#, with: "[redacted]", options: .regularExpression)
            .replacingOccurrences(of: token, with: "[redacted]", options: .caseInsensitive)
        let words = reason.lowercased().split { !$0.isLetter && !$0.isNumber }
        let normalized = words.joined(separator: " ")
        if words.contains("quota") || words.contains("daily") || words.contains("limit") ||
            normalized.contains("rate limited") || normalized.contains("too many requests") {
            return OpenCellIDStore.dailyLimit
        }
        if words.contains("token") || words.contains("apikey") || normalized.contains("api key") {
            return OpenCellIDStore.badToken
        }
        if normalized.contains("not found") || normalized.contains("no data") {
            return OpenCellIDStore.missingArchive
        }
        if responseStatus == 401 || responseStatus == 403 { return OpenCellIDStore.badToken }
        if message != nil {
            // Only display structured errors, and omit URLs and any reflected credentials.
            let reason = reason.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let decoded = reason.removingPercentEncoding ?? reason
            if !reason.isEmpty, decoded.range(of: token, options: .caseInsensitive) == nil {
                return ParrotError(code: "tower_server_error", message: "OpenCelliD couldn’t provide the tower file. \(reason.prefix(240))")
            }
            return ParrotError(code: "tower_server_error", message: "OpenCelliD couldn’t provide the tower file.")
        }
        if responseStatus != 200 {
            return ParrotError(code: "tower_server_error", message: "OpenCelliD couldn’t provide the tower file (HTTP \(responseStatus)).")
        }
        return CellTowerIndex.invalidExport
    }
}
