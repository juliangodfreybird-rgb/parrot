import Darwin
import Foundation
import Testing
import zlib
@testable import ParrotCore

struct SignalStoreTests {
    @Test func downloadsEveryMCCAndReopensTheIndexForOfflineEstimation() async throws {
        try await withStore { store, stub, directory in
            #expect(store.availableCountries.first { $0.isoCode == "US" }?.mobileCountryCodes == Array(310...316))
            #expect(await !store.hasToken())
            try await store.setToken("  \(stub.token)\n")
            #expect(await store.hasToken())
            let progress = ProgressLog()
            try await store.download(countryCode: "gb", progress: progress.record)
            let installed = try #require(await store.installedCountries().first)
            #expect(installed.isoCode == "GB")
            #expect(installed.towerCount == 13)
            #expect(installed.downloadedAt != nil)
            #expect(stub.files == ["234.csv.gz", "235.csv.gz"])
            #expect(stub.requests.allSatisfy { $0.url?.path == "/ocid/downloads" })
            #expect(progress.values.first == 0)
            #expect(progress.values.last == 1)
            #expect(progress.values == progress.values.sorted())
            #expect(progress.values.allSatisfy { (0...1).contains($0) })
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["GB.towers"])

            let reopened = OpenCellIDStore(directory: directory, session: stub.session, tokenStorage: MemoryTokenStorage())
            #expect(await reopened.installedCountries() == [installed])
            let estimator = LocalSignalEstimator(towers: reopened)
            let cases: [(Coordinate, RoadKind, SignalLevel)] = [
                (.init(latitude: 51.5, longitude: -0.1), .track, .four),
                (.init(latitude: 51.5, longitude: 0.005), .ruralRoad, .three),
                (.init(latitude: 51.5, longitude: -0.05), .track, .two),
                (.init(latitude: 51.6, longitude: -0.1), .urbanStreet, .one),
                (.init(latitude: 51.5, longitude: -0.1), .tunnel, .one),
                (.init(latitude: 40, longitude: 179.999), .highway, .three),
                (.init(latitude: 20, longitude: 20), .urbanStreet, .four)
            ]
            for (point, kind, level) in cases {
                let route = signalTestRoute(start: point, lengths: [250], kinds: [kind])
                #expect(await estimator.annotate(route).segments.map(\.signalEstimate) == [level])
            }
            let startingPoint = Coordinate(latitude: 51.5, longitude: -0.1)
            let path = (0...900).map { MovementGeodesy.offset(from: startingPoint, east: Double($0) * 10, north: 0) }
            let segment = RouteSegment(startIndex: 0, endIndex: 900, typicalSpeedMps: 12,
                                       speedLimitMps: 14.3, roadKind: .ruralRoad)
            let longRoute = movementTestRoute(mode: .drive, path: path, segments: [segment])
            let annotated = await estimator.annotate(longRoute)
            #expect(annotated.path == path)
            #expect(annotated.segments.first?.signalEstimate == .four)
            #expect(annotated.segments.contains { $0.signalEstimate == .two })
            #expect(annotated.segments.allSatisfy { $0.typicalSpeedMps == 12 && $0.speedLimitMps == 14.3 })
            #expect(annotated.segments.last?.endIndex == path.count - 1)
            #expect(stub.requests.count == 2)
            try await store.setToken(nil)
            #expect(await !store.hasToken())
            await reopened.remove(countryCode: "GB")
            #expect(await reopened.installedCountries().isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    @Test func cancelledReplacementKeepsThePriorCountryAndCleansStaging() async throws {
        try await withStore { store, stub, directory in
            try await store.setToken(stub.token)
            try await store.download(countryCode: "GB") { _ in }
            let installed = await store.installedCountries()
            stub.set(.stall, for: "235.csv.gz")
            let transfer = Task { try await store.download(countryCode: "GB") { _ in } }
            let deadline = ContinuousClock.now + .seconds(3)
            while stub.requests.count < 4 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(stub.requests.count == 4)
            transfer.cancel()
            guard case let .failure(error) = await transfer.result else {
                Issue.record("Expected cancellation")
                return
            }
            #expect((error as? ParrotError)?.code == "cancelled")
            #expect(await store.installedCountries() == installed)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["GB.towers"])
        }
    }

    @Test func rejectsAnEchoedURLWithAnUnexpectedContentTypeAndKeepsTheInstalledIndex() async throws {
        try await withStore { store, stub, directory in
            try await store.setToken(stub.token)
            try await store.download(countryCode: "GB") { _ in }
            let installed = await store.installedCountries()
            let file = directory.appending(path: "GB.towers")
            let original = try Data(contentsOf: file)
            stub.set(.echoURL, for: "234.csv.gz")

            do throws(ParrotError) {
                try await store.download(countryCode: "GB") { _ in }
                Issue.record("Expected the wrong content type to be rejected.")
            } catch {
                #expect(error.code == "tower_invalid_export")
                #expect(!error.message.contains(stub.token))
            }
            #expect(await store.installedCountries() == installed)
            #expect(try Data(contentsOf: file) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["GB.towers"])
        }
    }

    private static let towerHeader = "radio,mcc,net,area,cell,unit,lon,lat,range,samples,changeable,created,updated,averageSignal"
    private static let tower235 = "LTE,235,10,42,0,,-179.999,40,500,10,1,0,0,-80"

    @Test(arguments: ["header", "columns", "field", "wrong-mcc", "invalid-share"])
    func rejectsInvalidCSVAndKeepsTheInstalledIndex(_ defect: String) async throws {
        try await withStore { store, stub, directory in
            try await store.setToken(stub.token)
            try await store.download(countryCode: "GB") { _ in }
            let installed = await store.installedCountries()
            let file = directory.appending(path: "GB.towers")
            let original = try Data(contentsOf: file)
            let wrongMCC = Self.tower235.replacingOccurrences(of: ",235,", with: ",234,")
            var header = Self.towerHeader
            var rows = Array(repeating: Self.tower235, count: 100)
            switch defect {
            case "header": header = header.replacingOccurrences(of: "lon,lat", with: "lat,lon")
            case "columns": rows[0] = "\(Self.tower235),extra"
            case "field": rows[0] = Self.tower235.replacingOccurrences(of: ",42,", with: ",invalid,")
            case "wrong-mcc": rows[0] = wrongMCC
            default:
                rows[50] = wrongMCC
                rows[99] = "truncated"
            }
            let replacement = try gzip(([header] + rows).joined(separator: "\n"))
            stub.set(.http(200, replacement), for: "235.csv.gz")

            do throws(ParrotError) {
                try await store.download(countryCode: "GB") { _ in }
                Issue.record("Expected the invalid CSV to be rejected.")
            } catch {
                #expect(error.code == "tower_invalid_export")
            }
            #expect(stub.files == ["234.csv.gz", "235.csv.gz", "234.csv.gz", "235.csv.gz"])
            #expect(await store.installedCountries() == installed)
            #expect(try Data(contentsOf: file) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["GB.towers"])
        }
    }

    @Test func acceptsOnePercentInvalidRowsAfterTheInitialRows() async throws {
        try await withStore { store, stub, _ in
            try await store.setToken(stub.token)
            let rows = Array(repeating: Self.tower235, count: 99) + ["truncated"]
            let csv = (["\u{FEFF}\(Self.towerHeader)"] + rows).joined(separator: "\r\n")
            stub.set(.http(200, try gzip(csv)), for: "235.csv.gz")
            try await store.download(countryCode: "GB") { _ in }
            #expect(await store.installedCountries().first?.towerCount == 111)
        }
    }

    @Test(arguments: [
        TowerExportLimits(compressedBytes: 376),
        TowerExportLimits(decompressedBytes: 904),
        TowerExportLimits(records: 15)
    ])
    func rejectsAnOverBudgetStreamBeforeCompletionAndKeepsTheInstalledIndex(_ limits: TowerExportLimits) async throws {
        try await withStore(limits: limits) { store, stub, directory in
            try await store.setToken(stub.token)
            try await store.download(countryCode: "GB") { _ in }
            let installed = await store.installedCountries()
            let file = directory.appending(path: "GB.towers")
            let original = try Data(contentsOf: file)
            // Two gzip members arrive without a declared length or a completion signal.
            let fixture = TowerStub.fixture234
            let moreRows = (0..<40).map { "LTE,234,10,42,\($0),0,-0.1,51.5,500,10,1,0,0,-80\n" }.joined()
            let chunks = [Data(fixture.prefix(5)), Data(fixture.dropFirst(5)), try gzip(moreRows)]
            stub.set(.stream(chunks), for: "234.csv.gz")

            do throws(ParrotError) {
                try await store.download(countryCode: "GB") { _ in }
                Issue.record("Expected the transfer budget to be enforced while streaming.")
            } catch {
                #expect(error.code == "tower_export_too_large")
            }
            #expect(await store.installedCountries() == installed)
            #expect(try Data(contentsOf: file) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["GB.towers"])
        }
    }

    @Test(arguments: [
        (TowerStub.Response.http(401, Data()), "tower_token"),
        (.oversizedHeader, "tower_export_too_large"),
        (.http(403, Data()), "tower_token"),
        (.http(429, Data()), "tower_daily_limit"),
        (.http(200, Data("Daily download limit reached".utf8)), "tower_daily_limit"),
        (.failure(.notConnectedToInternet), "tower_offline"),
        (.diskFull, "tower_disk_full"),
        (.http(200, Data([0x1f, 0x8b, 0x08, 0, 0])), "tower_invalid_export")
    ])
    fileprivate func reportsPlainEnglishErrorsWithoutLeakingTheToken(_ response: TowerStub.Response, _ code: String) async throws {
        try await withStore { store, stub, directory in
            try await store.setToken(stub.token)
            stub.set(response, for: "234.csv.gz")
            do throws(ParrotError) {
                try await store.download(countryCode: "GB") { _ in }
                Issue.record("Expected the tower download to fail")
            } catch {
                #expect(error.code == code)
                #expect(!error.message.contains(stub.token))
                #expect(!error.message.contains("https://"))
            }
            #expect(stub.files == ["234.csv.gz"])
            #expect(await store.installedCountries().isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    private func withStore(
        limits: TowerExportLimits = .init(), _ test: (OpenCellIDStore, TowerStub, URL) async throws -> Void
    ) async throws {
        let testRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: ".build", directoryHint: .isDirectory)
        let directory = testRoot.appending(path: "tower-tests-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stub = TowerStub()
        let store = OpenCellIDStore(
            directory: directory, session: stub.session, tokenStorage: MemoryTokenStorage(), limits: limits
        )
        try await test(store, stub, directory)
    }

    private func gzip(_ csv: String) throws -> Data {
        var stream = z_stream()
        let initialized = deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16,
                                       8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        try #require(initialized == Z_OK)
        defer { deflateEnd(&stream) }
        var source = Array(csv.utf8)
        var compressed = [UInt8](repeating: 0, count: Int(deflateBound(&stream, UInt(source.count))))
        let result = source.withUnsafeMutableBufferPointer { input in
            compressed.withUnsafeMutableBufferPointer { output in
                stream.next_in = input.baseAddress
                stream.avail_in = UInt32(input.count)
                stream.next_out = output.baseAddress
                stream.avail_out = UInt32(output.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        try #require(result == Z_STREAM_END)
        return Data(compressed.prefix(Int(stream.total_out)))
    }
}

private final class MemoryTokenStorage: OpenCellIDTokenStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    func readToken() -> String? { lock.withLock { token } }
    func writeToken(_ token: String?) { lock.withLock { self.token = token } }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var progress: [Double] = []
    var values: [Double] { lock.withLock { progress } }
    func record(_ fraction: Double?) {
        if let fraction { lock.withLock { progress.append(fraction) } }
    }
}

private final class TowerStub: Sendable {
    enum Response: Sendable {
        case http(Int, Data)
        case failure(URLError.Code)
        case diskFull
        case stream([Data])
        case oversizedHeader
        case echoURL
        case stall
    }

    let token = "mock+\(UUID())&token"
    let session: URLSession
    private let script = Script()

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
        session = URLSession(configuration: configuration)
        StubProtocol.registry.insert(script, for: token)
    }

    deinit {
        session.invalidateAndCancel()
        StubProtocol.registry.remove(token)
    }

    var requests: [URLRequest] { script.lock.withLock { script.requests } }
    var files: [String] { requests.compactMap { Self.query("file", in: $0) } }
    func set(_ response: Response, for file: String) { script.lock.withLock { script.responses[file] = response } }

    private static func query(_ name: String, in request: URLRequest) -> String? {
        guard let url = request.url else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    private final class Script: @unchecked Sendable {
        let lock = NSLock()
        var requests: [URLRequest] = []
        var responses: [String: Response] = ["234.csv.gz": .http(200, fixture234), "235.csv.gz": .http(200, fixture235)]
    }

    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var scripts: [String: Script] = [:]
        func insert(_ script: Script, for token: String) { lock.withLock { scripts[token] = script } }
        func remove(_ token: String) { lock.withLock { scripts[token] = nil } }
        func script(for token: String) -> Script? { lock.withLock { scripts[token] } }
    }

    private final class StubProtocol: URLProtocol, @unchecked Sendable {
        static let registry = Registry()
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let token = TowerStub.query("token", in: request), let script = Self.registry.script(for: token),
                  let url = request.url, let file = TowerStub.query("file", in: request),
                  TowerStub.query("type", in: request) == "mcc" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let response = script.lock.withLock {
                script.requests.append(request)
                return script.responses[file] ?? .failure(.resourceUnavailable)
            }
            switch response {
            case let .http(status, body):
                let type = body.starts(with: [0x1f, 0x8b]) ? "application/gzip" : "text/plain"
                sendHeaders(url, status: status, type: type, length: body.count)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            case let .stream(chunks):
                sendHeaders(url, type: "application/octet-stream")
                for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
            case .oversizedHeader:
                sendHeaders(url, type: "application/gzip", length: 600_000_001)
            case .echoURL:
                let echo = Data(url.absoluteString.utf8)
                sendHeaders(url, type: "image/png", length: echo.count)
                client?.urlProtocol(self, didLoad: echo)
                client?.urlProtocolDidFinishLoading(self)
            case let .failure(code):
                client?.urlProtocol(self, didFailWithError: URLError(code, userInfo: [NSURLErrorFailingURLErrorKey: url]))
            case .diskFull:
                client?.urlProtocol(self, didFailWithError: CocoaError(.fileWriteOutOfSpace))
            case .stall:
                break
            }
        }

        private func sendHeaders(_ url: URL, status: Int = 200, type: String, length: Int? = nil) {
            var headers = ["Content-Type": type]
            if let length { headers["Content-Length"] = String(length) }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }

        override func stopLoading() {}
    }

    // Synthetic CSV exports with a header, eight dense records, four sparse records
    // and a record across the antimeridian. No OpenCelliD data or credentials.
    static let fixture234 = Data(base64Encoded:
        "H4sIAAAAAAAC/33SS2rDMBAG4H3OMjUzsmRbByjdNCunB5jKwjUoSnCcnr92HiKagiSEHswHP4xmHqYTHJ2D6Bfg2TM4HwJc47RAOEUIvMDMcfRw4eM5+Au4n+3K38GDW+sXP8D1PNx2/vUzj76fxshh93l4B1VrIAStANf5hhXhNsBQZR6nda0VdC/ocPe1P/Qvju4OrbXCUe4++v0LU4l1gqmc5SnrxFrB6mJKnVwjnC6lNIkZwUwpZZOYFqwppmyTq4VrSym7BzP/WteVUtrtvcIby5QtNxyfjnJHWApJ9GRKMPFP/gDo3r6w8wIAAA=="
    )!
    private static let fixture235 = Data(base64Encoded:
        "H4sIAAAAAAAC/yWKUQ7CMAxD/3cWM6WDCXoA/vgbFwhtVCpl3dR1nJ8wbFmWrVc55gVzCCjSwFUYQVSxl9ygS4FyQ+WSBBvPq8qG8P5NfqkgGN8kYl/j0fyRykmmnApr93jeMZxHOMJlAJlP7up77z2RXdTTIYwWY9wfuVH3BWPf+KaVAAAA"
    )!
}
