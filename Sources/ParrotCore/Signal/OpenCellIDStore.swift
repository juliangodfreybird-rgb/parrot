import Darwin
import Foundation

public actor OpenCellIDStore: CellTowerData {
    public nonisolated var availableCountries: [CellTowerCountry] { Self.countries }

    private struct Transfer {
        let id: UUID
        let task: Task<CellTowerIndex, any Error>
    }

    private let directory: URL
    private let configuration: URLSessionConfiguration
    private let limits: TowerExportLimits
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

    init(
        directory: URL, session: URLSession, tokenStorage: any OpenCellIDTokenStorage,
        limits: TowerExportLimits = .init()
    ) {
        self.directory = directory
        self.tokenStorage = tokenStorage
        self.limits = limits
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
        self.configuration = configuration
    }

    public func installedCountries() async -> [CellTowerCountry] {
        let indexes = loadIndexes()
        return availableCountries.compactMap { country in
            guard let index = indexes[country.isoCode] else { return nil }
            var installed = country
            installed.towerCount = index.towerCount
            installed.downloadedAt = index.downloadedAt
            installed.missingMobileCountryCodes = index.missingMobileCountryCodes
            return installed
        }
    }

    public func hasToken() async -> Bool {
        (ParrotLog.optional(.network, "OpenCellIDStore.hasToken", operation: { try tokenStorage.readToken() }))?.isEmpty == false
    }

    public func setToken(_ token: String?) async throws(ParrotError) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try tokenStorage.writeToken(trimmed?.isEmpty == false ? trimmed : nil)
        } catch {
            ParrotLog.failure(.network, "OpenCellIDStore.setToken", error)
            throw KeychainOpenCellIDTokenStorage.unavailable
        }
    }

    /// Check API authentication with one cell lookup, using API credits instead of a file download.
    public func testToken(_ token: String) async throws(ParrotError) {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw Self.badToken }
        // OpenCelliD's documented example cell. A "Cell not found" reply still confirms authentication.
        var endpoint = URLComponents(string: "https://opencellid.org/cell/get?mcc=260&mnc=2&lac=10250&cellid=26511&radio=UMTS&format=json")!
        endpoint.queryItems?.append(URLQueryItem(name: "key", value: token))
        endpoint.percentEncodedQuery = endpoint.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = endpoint.url else { throw Self.badToken }
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let response: URLResponse
        let data: Data
        do {
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            (data, response) = try await session.data(for: request, delegate: RejectRedirects())
        } catch {
            ParrotLog.failure(.network, "OpenCellIDStore.testToken", error)
            let friendly = Self.friendlyError(for: error)
            if friendly.code == "tower_offline" { throw friendly }
            throw Self.tokenCheckFailed
        }
        guard let http = response as? HTTPURLResponse else { throw Self.tokenCheckFailed }
        let lookup = ParrotLog.optional(.network, "OpenCellIDStore.testToken", operation: { try JSONDecoder().decode(CellLookup.self, from: data) })
        if http.statusCode == 401 || lookup?.code == 2 { throw Self.badToken }
        if http.statusCode == 429 || lookup?.code == 7 {
            throw ParrotLog.recorded(.network, code: "tower_api_limit", message: "OpenCelliD’s daily API lookup limit was reached. Try testing the token tomorrow.")
        }
        if http.statusCode == 403 || lookup?.code == 4 {
            throw ParrotLog.recorded(.network, code: "tower_api_access", message: "OpenCelliD refused API access for this token.")
        }
        guard http.statusCode == 200, let lookup,
              (lookup.code == nil && lookup.lat != nil && lookup.lon != nil) ||
                (lookup.code == 1 && lookup.error?.lowercased() == "cell not found")
        else { throw Self.tokenCheckFailed }
    }

    private struct CellLookup: Decodable {
        let lat: Double?
        let lon: Double?
        let code: Int?
        let error: String?
    }

    public func download(countryCode: String, progress: @escaping @Sendable (Double?) -> Void) async throws(ParrotError) {
        let code = countryCode.uppercased()
        guard let country = availableCountries.first(where: { $0.isoCode == code }) else {
            throw ParrotLog.recorded(.network, code: "tower_country", message: "Parrot doesn’t have a tower download for that country.")
        }
        guard transfers[code] == nil else {
            throw ParrotLog.recorded(.network, code: "tower_download_active", message: "This country’s tower data is already downloading.")
        }
        let token: String?
        do { token = try tokenStorage.readToken() }
        catch {
            ParrotLog.failure(.network, "OpenCellIDStore.download", error)
            throw KeychainOpenCellIDTokenStorage.unavailable
        }
        guard let token, !token.isEmpty else { throw Self.badToken }

        let id = UUID()
        let staging = directory.appending(path: ".download-\(id.uuidString)", directoryHint: .isDirectory)
        let file = staging.appending(path: "towers.index")
        let worker = Task.detached(priority: .utility) { [configuration, limits] in
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            return try await Self.prepare(
                country, token: token, configuration: configuration, limits: limits, indexFile: file, progress: progress
            )
        }
        transfers[code] = Transfer(id: id, task: worker)
        defer {
            if transfers[code]?.id == id { transfers[code] = nil }
            ParrotLog.optional(.network, "OpenCellIDStore.download", operation: { try FileManager.default.removeItem(at: staging) })
        }

        do {
            let index = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            try Task.checkCancellation()
            guard transfers[code]?.id == id else { throw CancellationError() }
            let current = loadIndexes()[code]
            try Task.checkCancellation()
            if let current, let missing = index.missingMobileCountryCodes {
                // Legacy indexes combined towers without recording which MCCs were present.
                let newlyMissing = missing.filter { !(current.missingMobileCountryCodes ?? []).contains($0) }
                if !newlyMissing.isEmpty {
                    let codes = newlyMissing.map(String.init).joined(separator: ", ")
                    throw ParrotLog.recorded(.network, code: "tower_no_data",
                        message: "OpenCelliD has no data for \(codes). Parrot kept the installed tower data.")
                }
            }
            try Self.install(file, at: indexFile(for: code))
            indexes?[code] = index
            progress(1)
        } catch {
            ParrotLog.failure(.network, "OpenCellIDStore.download", error)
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
            ParrotLog.failure(.network, "OpenCellIDStore.remove", error)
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
            if Task.isCancelled { return loaded }
            loaded[country.isoCode] = ParrotLog.optional(.network, "OpenCellIDStore.loadIndexes", operation: { try CellTowerIndex(contentsOf: indexFile(for: country.isoCode)) })
        }
        if !Task.isCancelled { indexes = loaded }
        return loaded
    }

    private func indexFile(for code: String) -> URL {
        directory.appending(path: "\(code).towers", directoryHint: .notDirectory)
    }

    private static func prepare(
        _ country: CellTowerCountry, token: String, configuration: URLSessionConfiguration,
        limits: TowerExportLimits, indexFile: URL,
        progress: @escaping @Sendable (Double?) -> Void
    ) async throws -> CellTowerIndex {
        let export = TowerExport(limits: limits)
        progress(0)
        let step = 0.9 / Double(country.mobileCountryCodes.count)
        var missingMobileCountryCodes: [Int] = []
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
            let request = TowerArchiveDownload.archiveRequest(to: endpoint)
            let download = TowerArchiveDownload(export: export, mcc: mcc, token: token) { fraction in
                progress(fraction.map { base + $0 * step * 0.8 })
            }
            do {
                try await download.run(request, configuration: configuration)
            } catch let error as ParrotError where error == missingArchive {
                ParrotLog.failure(.network, "OpenCellIDStore.prepare", error)
                missingMobileCountryCodes.append(mcc)
            }
            progress(base + step)
        }
        guard missingMobileCountryCodes.count < country.mobileCountryCodes.count else { throw missingArchive }
        try Task.checkCancellation()
        try export.builder.write(to: indexFile, missingMobileCountryCodes: missingMobileCountryCodes)
        try Task.checkCancellation()
        return try CellTowerIndex(contentsOf: indexFile)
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

    static let badToken = ParrotError(code: "tower_token", message:
        "OpenCelliD needs a valid access token. Check your token in Parrot Settings.")

    static let dailyLimit = ParrotError(code: "tower_daily_limit", message:
        "OpenCelliD’s daily download limit was reached. Try downloading again tomorrow.")

    static let missingArchive = ParrotError(code: "tower_no_data", message:
        "OpenCelliD has no tower files for this country.")

    static let rejectedRedirect = ParrotError(code: "tower_redirect", message:
        "OpenCelliD redirected the download too many times or to an untrusted address.")

    private static let tokenCheckFailed = ParrotError(code: "tower_token_check", message:
        "OpenCelliD couldn’t verify the token. Try again later.")

    private static func friendlyError(for error: any Error) -> ParrotError {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
            return ParrotError(code: "cancelled", message: "The tower download was cancelled.")
        }
        if let friendly = error as? ParrotError { return friendly }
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
