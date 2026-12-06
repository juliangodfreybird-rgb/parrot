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

    private let transfer = OSAllocatedUnfairLock(initialState: Transfer())
    private let export: TowerExport
    private let mcc: Int
    private let progress: @Sendable (Double?) -> Void
    private var expectedBytes: Int64 = -1
    private var receivedBytes = 0
    private var parser: TowerArchiveParser?
    private var diagnostic = Data()
    private var failure: (any Error)?

    init(export: TowerExport, mcc: Int, progress: @escaping @Sendable (Double?) -> Void) {
        self.export = export
        self.mcc = mcc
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
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            try checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw CellTowerIndex.invalidExport }
            switch http.statusCode {
            case 401, 403: throw OpenCellIDStore.badToken
            case 429: throw OpenCellIDStore.dailyLimit
            case 200: break
            default: throw CellTowerIndex.invalidExport
            }
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            guard encoding == nil || encoding == "identity" else { throw CellTowerIndex.invalidExport }

            let type = http.value(forHTTPHeaderField: "Content-Type")?
                .split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            if Self.archiveTypes.contains(type) {
                expectedBytes = response.expectedContentLength
                guard expectedBytes <= export.remainingCompressedBytes else { throw TowerExport.tooLarge }
                parser = try TowerArchiveParser(export: export, mcc: mcc)
            } else if type != "text/plain" && type != "text/html" && type != "application/json" {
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

    private var diagnosticError: ParrotError {
        let body = String(decoding: diagnostic, as: UTF8.self).lowercased()
        if body.contains("quota") || body.contains("too many requests") ||
            (body.contains("limit") && (body.contains("daily") || body.contains("download"))) {
            return OpenCellIDStore.dailyLimit
        }
        if body.contains("invalid token") || body.contains("invalid api key") || body.contains("invalid access token") {
            return OpenCellIDStore.badToken
        }
        return CellTowerIndex.invalidExport
    }
}
