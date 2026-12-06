import Darwin
import Foundation

public actor OpenCellIDStore: CellTowerData {
    public nonisolated var availableCountries: [CellTowerCountry] { Self.countries }

    private struct Transfer {
        let id: UUID
        let task: Task<CellTowerIndex, any Error>
    }

    private let directory: URL
    private let session: URLSession
    private let tokenStorage: any OpenCellIDTokenStorage
    private var transfers: [String: Transfer] = [:]
    private var indexes: [String: CellTowerIndex]?

    public init(
        directory: URL = URL.applicationSupportDirectory.appending(path: "Parrot/CellTowers", directoryHint: .isDirectory),
        session: URLSession = .shared,
        keychainService: String = "app.parrot.opencellid"
    ) {
        self.init(directory: directory, session: session,
                  tokenStorage: KeychainOpenCellIDTokenStorage(service: keychainService))
    }

    init(directory: URL, session: URLSession, tokenStorage: any OpenCellIDTokenStorage) {
        self.directory = directory
        self.tokenStorage = tokenStorage
        // Preserve injected URL protocols and timeouts. An ephemeral configuration
        // also prevents a supplied background session from persisting the request.
        let supplied = session.configuration
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = supplied.protocolClasses
        configuration.timeoutIntervalForRequest = supplied.timeoutIntervalForRequest
        configuration.timeoutIntervalForResource = supplied.timeoutIntervalForResource
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        self.session = URLSession(configuration: configuration)
    }

    deinit { session.finishTasksAndInvalidate() }

    public func installedCountries() async -> [CellTowerCountry] {
        let indexes = loadIndexes()
        return availableCountries.compactMap { country in
            guard let index = indexes[country.isoCode] else { return nil }
            var installed = country
            installed.towerCount = index.towerCount
            installed.downloadedAt = index.downloadedAt
            return installed
        }
    }

    public func hasToken() async -> Bool {
        (try? tokenStorage.readToken())?.isEmpty == false
    }

    public func setToken(_ token: String?) async throws(ParrotError) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try tokenStorage.writeToken(trimmed?.isEmpty == false ? trimmed : nil)
        } catch {
            throw KeychainOpenCellIDTokenStorage.unavailable
        }
    }

    public func download(countryCode: String, progress: @escaping @Sendable (Double?) -> Void) async throws(ParrotError) {
        let code = countryCode.uppercased()
        guard let country = availableCountries.first(where: { $0.isoCode == code }) else {
            throw ParrotError(code: "tower_country", message: "Parrot doesn’t have a tower download for that country.")
        }
        guard transfers[code] == nil else {
            throw ParrotError(code: "tower_download_active", message: "This country’s tower data is already downloading.")
        }
        let token: String?
        do { token = try tokenStorage.readToken() }
        catch { throw KeychainOpenCellIDTokenStorage.unavailable }
        guard let token, !token.isEmpty else { throw Self.badToken }

        let id = UUID()
        let staging = directory.appending(path: ".download-\(id.uuidString)", directoryHint: .isDirectory)
        let file = staging.appending(path: "towers.index")
        let worker = Task.detached(priority: .utility) { [session] in
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            return try await Self.prepare(country, token: token, session: session, indexFile: file, progress: progress)
        }
        transfers[code] = Transfer(id: id, task: worker)
        defer {
            if transfers[code]?.id == id { transfers[code] = nil }
            try? FileManager.default.removeItem(at: staging)
        }

        do {
            let index = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            try Task.checkCancellation()
            guard transfers[code]?.id == id else { throw CancellationError() }
            _ = loadIndexes()
            try Task.checkCancellation()
            try Self.install(file, at: indexFile(for: code))
            indexes?[code] = index
            progress(1)
        } catch {
            throw Self.friendlyError(for: error)
        }
    }

    public func remove(countryCode: String) async {
        let code = countryCode.uppercased()
        guard availableCountries.contains(where: { $0.isoCode == code }) else { return }
        transfers.removeValue(forKey: code)?.task.cancel()
        let file = indexFile(for: code)
        do {
            try FileManager.default.removeItem(at: file)
            indexes?[code] = nil
        } catch {
            if !FileManager.default.fileExists(atPath: file.path) { indexes?[code] = nil }
        }
    }

    func towerIndexes() -> [CellTowerIndex] {
        Array(loadIndexes().values)
    }

    @discardableResult
    private func loadIndexes() -> [String: CellTowerIndex] {
        if let indexes { return indexes }
        var loaded: [String: CellTowerIndex] = [:]
        for country in availableCountries {
            loaded[country.isoCode] = try? CellTowerIndex(contentsOf: indexFile(for: country.isoCode))
        }
        indexes = loaded
        return loaded
    }

    private func indexFile(for code: String) -> URL {
        directory.appending(path: "\(code).towers", directoryHint: .notDirectory)
    }

    private static func prepare(
        _ country: CellTowerCountry, token: String, session: URLSession, indexFile: URL,
        progress: @escaping @Sendable (Double?) -> Void
    ) async throws -> CellTowerIndex {
        var builder = CellTowerIndex.Builder()
        progress(0)
        let step = 0.9 / Double(country.mobileCountryCodes.count)
        for (index, mcc) in country.mobileCountryCodes.enumerated() {
            try Task.checkCancellation()
            let base = Double(index) * step
            var url = URLComponents()
            url.scheme = "https"
            url.host = "opencellid.org"
            url.path = "/ocid/downloads"
            url.queryItems = [URLQueryItem(name: "token", value: token), URLQueryItem(name: "type", value: "mcc"),
                              URLQueryItem(name: "file", value: "\(mcc).csv.gz")]
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let endpoint = url.url else { throw badToken }
            var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let delegate = TowerDownloadDelegate { fraction in
                progress(fraction.map { base + $0 * step * 0.8 })
            }
            try await downloadArchive(request, with: session, delegate: delegate, mcc: mcc, into: &builder)
            progress(base + step)
        }
        try builder.write(to: indexFile)
        try Task.checkCancellation()
        return try CellTowerIndex(contentsOf: indexFile)
    }

    private static func downloadArchive(
        _ request: URLRequest, with session: URLSession, delegate: TowerDownloadDelegate, mcc: Int,
        into builder: inout CellTowerIndex.Builder
    ) async throws {
        // URLSession streams the response body into a temporary file.
        let (archive, response) = try await session.download(for: request, delegate: delegate)
        defer { try? FileManager.default.removeItem(at: archive) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw CellTowerIndex.invalidExport }
        let file = try FileHandle(forReadingFrom: archive)
        defer { try? file.close() }
        let prefix = try file.read(upToCount: 4_096) ?? Data()
        let isGzip = prefix.starts(with: [0x1f, 0x8b])
        let body = isGzip ? "" : String(decoding: prefix, as: UTF8.self).lowercased()
        if http.statusCode == 429 || body.contains("quota") || body.contains("too many requests") ||
            (body.contains("limit") && (body.contains("daily") || body.contains("download"))) { throw dailyLimit }
        if http.statusCode == 401 || http.statusCode == 403 || body.contains("invalid token") ||
            body.contains("invalid api key") || body.contains("invalid access token") { throw badToken }
        guard (200..<300).contains(http.statusCode), isGzip else { throw CellTowerIndex.invalidExport }
        try builder.appendGzip(archive, mcc: mcc)
    }

    private static func install(_ staged: URL, at destination: URL) throws {
        // Both paths are under the same directory, so rename replaces an old index atomically.
        try staged.withUnsafeFileSystemRepresentation { from in
            try destination.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { throw POSIXError(.EINVAL) }
                guard Darwin.rename(from, to) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        }
    }

    private static let badToken = ParrotError(code: "tower_token", message:
        "OpenCelliD needs a valid access token. Check your token in Parrot Settings.")

    private static let dailyLimit = ParrotError(code: "tower_daily_limit", message:
        "OpenCelliD’s daily download limit was reached. Try downloading again tomorrow.")

    private static func friendlyError(for error: any Error) -> ParrotError {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
            return ParrotError(code: "cancelled", message: "The tower download was cancelled.")
        }
        switch (error as? ParrotError)?.code {
        case badToken.code: return badToken
        case dailyLimit.code: return dailyLimit
        case CellTowerIndex.invalidExport.code: return CellTowerIndex.invalidExport
        default: break
        }
        if isOutOfSpace(error as NSError) {
            return ParrotError(code: "tower_disk_full", message: "There isn’t enough disk space for this country’s tower data.")
        }
        if let network = error as? URLError,
           [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
            .dnsLookupFailed, .timedOut, .internationalRoamingOff, .dataNotAllowed].contains(network.code) {
            return ParrotError(code: "tower_offline", message:
                "Parrot couldn’t connect to OpenCelliD. Check your internet connection and try again.")
        }
        // Never surface system or server error descriptions: either can embed the request URL.
        return ParrotError(code: "tower_download_failed", message: "Parrot couldn’t save the OpenCelliD tower data. Try again.")
    }

    private static func isOutOfSpace(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain && (error.code == Int(ENOSPC) || error.code == Int(EDQUOT)) { return true }
        if error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isOutOfSpace(underlying) }
        return false
    }

    private static let countries: [CellTowerCountry] = [
        ("AR", "Argentina", [722]), ("AU", "Australia", [505]), ("AT", "Austria", [232]),
        ("BE", "Belgium", [206]), ("BR", "Brazil", [724]), ("CA", "Canada", [302]),
        ("CL", "Chile", [730]), ("CN", "China", [460]), ("CO", "Colombia", [732]),
        ("CZ", "Czechia", [230]), ("DK", "Denmark", [238]), ("EG", "Egypt", [602]),
        ("FI", "Finland", [244]), ("FR", "France", [208]), ("DE", "Germany", [262]),
        ("GR", "Greece", [202]), ("HU", "Hungary", [216]), ("IN", "India", [404, 405]),
        ("ID", "Indonesia", [510]), ("IE", "Ireland", [272]), ("IL", "Israel", [425]),
        ("IT", "Italy", [222]), ("JP", "Japan", [440, 441]), ("KE", "Kenya", [639]),
        ("MY", "Malaysia", [502]), ("MX", "Mexico", [334]), ("NL", "Netherlands", [204]),
        ("NZ", "New Zealand", [530]), ("NG", "Nigeria", [621]), ("NO", "Norway", [242]),
        ("PK", "Pakistan", [410]), ("PH", "Philippines", [515]), ("PL", "Poland", [260]),
        ("PT", "Portugal", [268]), ("RO", "Romania", [226]), ("SA", "Saudi Arabia", [420]),
        ("SG", "Singapore", [525]), ("ZA", "South Africa", [655]), ("KR", "South Korea", [450]),
        ("ES", "Spain", [214]), ("SE", "Sweden", [240]), ("CH", "Switzerland", [228]),
        ("TW", "Taiwan", [466]), ("TH", "Thailand", [520]), ("TR", "Türkiye", [286]),
        ("UA", "Ukraine", [255]), ("AE", "United Arab Emirates", [424]), ("GB", "United Kingdom", [234, 235]),
        ("US", "United States", Array(310...316)), ("VN", "Vietnam", [452])
    ].map { CellTowerCountry(isoCode: $0.0, name: $0.1, mobileCountryCodes: $0.2) }
}

private final class TowerDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let progress: @Sendable (Double?) -> Void

    init(progress: @escaping @Sendable (Double?) -> Void) { self.progress = progress }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        let fraction = totalBytesExpectedToWrite > 0
            ? min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) : nil
        progress(fraction)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
