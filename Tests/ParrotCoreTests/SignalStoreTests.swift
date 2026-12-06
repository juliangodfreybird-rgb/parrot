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
            #expect(installed.missingMobileCountryCodes == [])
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
        (.json(200, #"{"status":"error","message":"INVALID_TOKEN"}"#), "tower_token"),
        (.json(400, #"{"status":"error","message":"Access token expired"}"#), "tower_token"),
        (.json(200, #"{"status":"error","message":"RATE_LIMITED"}"#), "tower_daily_limit"),
        (.json(403, #"{"status":"error","message":"Quota exhausted"}"#), "tower_token"),
        (.json(400, #"{"status":"error","message":"Quota exhausted"}"#), "tower_daily_limit"),
        (.json(429, #"{"status":"error","message":"INVALID_TOKEN"}"#), "tower_daily_limit"),
        (.json(200, #"{"status":"error","message":"Daily allowance exhausted"}"#), "tower_daily_limit"),
        (.json(400, #"{"status":"error","message":"Download limit reached"}"#), "tower_daily_limit"),
        (.http(502, Data()), "tower_server_error"),
        (.http(200, Data("Daily download limit reached".utf8)), "tower_daily_limit"),
        (.failure(.notConnectedToInternet), "tower_offline"),
        (.diskFull, "tower_disk_full"),
        (.http(200, Data([0x1f, 0x8b, 0x08, 0, 0])), "tower_invalid_export"),
        // A bare or non-JSON 404 is not proof that one MCC is missing, so the whole country fails.
        (.http(404, Data()), "tower_server_error"),
        (.http(404, Data("<html><body>Not Found</body></html>".utf8)), "tower_server_error"),
        (.json(404, #"{"status":"error","message":"Exports are being generated"}"#), "tower_server_error"),
        (.http(404, Data("FILE_NOT_FOUND".utf8)), "tower_server_error"),
        (.http(200, Data("FILE_NOT_FOUND".utf8)), "tower_server_error")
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

    @Test(arguments: [
        TowerStub.Response.json(404, #"{"status":"error","message":"FILE_NOT_FOUND"}"#),
        .json(200, #"{"status":"error","message":"FILE_NOT_FOUND"}"#),
        .json(400, #"{"status":"error","code":"FILE_NOT_FOUND","message":"The requested archive is unavailable"}"#)
    ])
    fileprivate func skipsMissingMCCAndInstallsTheRest(_ response: TowerStub.Response) async throws {
        try await withStore { store, stub, directory in
            try await store.setToken(stub.token)
            for mcc in 310...316 {
                stub.set(response, for: "\(mcc).csv.gz")
            }
            let tower = Self.tower235.replacingOccurrences(of: "LTE,235", with: "LTE,311")
            stub.set(.http(200, try gzip(Self.towerHeader + "\n" + tower + "\n")), for: "311.csv.gz")
            try await store.download(countryCode: "US") { _ in }
            #expect(stub.files == (310...316).map { "\($0).csv.gz" })
            let installed = await store.installedCountries()
            #expect(installed.map(\.isoCode) == ["US"])
            #expect(installed.first?.towerCount == 1)
            #expect(installed.first?.missingMobileCountryCodes == [310, 312, 313, 314, 315, 316])

            let reopened = OpenCellIDStore(directory: directory, session: stub.session, tokenStorage: MemoryTokenStorage())
            #expect(await reopened.installedCountries() == installed)

            // Updating an already partial download is allowed if it loses no installed region.
            try await store.download(countryCode: "US") { _ in }
            #expect(await store.installedCountries().first?.missingMobileCountryCodes == installed.first?.missingMobileCountryCodes)
        }
    }

    @Test(arguments: [false, true])
    func aMissingPreviouslyInstalledMCCPreservesTheIndex(legacy: Bool) async throws {
        try await withStore { store, stub, directory in
            try await store.setToken(stub.token)
            try await store.download(countryCode: "GB") { _ in }
            let file = directory.appending(path: "GB.towers")
            if legacy {
                // Version 1 used the same layout with no missing-MCC field.
                var index = try Data(contentsOf: file)
                index[4] = 1
                index.removeSubrange(24..<28)
                try index.write(to: file, options: .atomic)
            }
            let original = try Data(contentsOf: file)
            let reopened = OpenCellIDStore(directory: directory, session: stub.session, tokenStorage: MemoryTokenStorage())
            try await reopened.setToken(stub.token)
            let installed = try #require(await reopened.installedCountries().first)
            #expect(installed.towerCount == 13)
            #expect(installed.missingMobileCountryCodes == (legacy ? nil : []))
            stub.set(.json(404, #"{"status":"error","message":"FILE_NOT_FOUND"}"#), for: "235.csv.gz")
            do throws(ParrotError) {
                try await reopened.download(countryCode: "GB") { _ in }
                Issue.record("Expected the replacement to preserve the existing index.")
            } catch {
                #expect(error.code == "tower_no_data")
                #expect(error.message.contains("235"))
            }
            #expect(await reopened.installedCountries() == [installed])
            #expect(try Data(contentsOf: file) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["GB.towers"])
        }
    }

    @Test func missingEveryMCCShowsTheNoDataReason() async throws {
        try await withStore { store, stub, directory in
            try await store.setToken(stub.token)
            stub.set(.json(404, #"{"status":"error","code":"FILE_NOT_FOUND","message":"File not found"}"#), for: "234.csv.gz")
            stub.set(.json(200, #"{"status":"error","message":"FILE_NOT_FOUND"}"#), for: "235.csv.gz")
            do throws(ParrotError) {
                try await store.download(countryCode: "GB") { _ in }
                Issue.record("Expected the country to have no available files.")
            } catch {
                #expect(error == OpenCellIDStore.missingArchive)
            }
            #expect(stub.files == ["234.csv.gz", "235.csv.gz"])
            #expect(await store.installedCountries().isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    @Test(arguments: [200, 503])
    func unknownServerErrorsUseOnlyTheFixedMessage(_ status: Int) async throws {
        try await withStore { store, stub, _ in
            try await store.setToken(stub.token)
            let encoded = stub.token.utf8.map { String(format: "%%2525%02X", $0) }.joined()
            stub.set(.json(status, #"{"status":"error","message":"Exports are being generated. \#(encoded) https://opencellid.org/ocid/downloads?token=\#(stub.token)"}"#), for: "234.csv.gz")
            do throws(ParrotError) {
                try await store.download(countryCode: "GB") { _ in }
                Issue.record("Expected the download to report the server error.")
            } catch {
                #expect(error.code == "tower_server_error")
                #expect(error.message == "OpenCelliD couldn't provide the tower file right now. Try again later.")
            }
        }
    }

    @Test(arguments: [
        (TowerStub.Response.json(503, #"{"status":"error","message":"FILE_NOT_FOUND"}"#), "tower_server_error"),
        (.http(404, Data()), "tower_server_error"),
        (.http(404, Data("<html><body>Not Found</body></html>".utf8)), "tower_server_error"),
        (.json(404, #"{"status":"error","message":"Exports are being generated"}"#), "tower_server_error"),
        (.json(401, #"{"status":"error","message":"FILE_NOT_FOUND"}"#), "tower_token"),
        (.json(403, #"{"status":"error","message":"FILE_NOT_FOUND"}"#), "tower_token"),
        (.json(429, #"{"status":"error","message":"FILE_NOT_FOUND"}"#), "tower_daily_limit"),
        (.json(400, #"{"status":"error","message":"NO_DATA"}"#), "tower_server_error"),
        (.json(200, #"{"status":"error","message":"No data for this MCC"}"#), "tower_server_error"),
        (.http(200, Data("File not found".utf8)), "tower_server_error"),
        (.http(400, Data(("FILE_NOT_FOUND" + String(repeating: " ", count: 4_096) + "other error").utf8)),
         "tower_server_error"),
    ])
    fileprivate func unconfirmedMissingMCCKeepsTheInstalledIndex(_ response: TowerStub.Response, _ code: String) async throws {
        try await withStore { store, stub, directory in
            try await store.setToken(stub.token)
            try await store.download(countryCode: "GB") { _ in }
            let installed = await store.installedCountries()
            let file = directory.appending(path: "GB.towers")
            let original = try Data(contentsOf: file)
            stub.set(response, for: "235.csv.gz")

            do throws(ParrotError) {
                try await store.download(countryCode: "GB") { _ in }
                Issue.record("Expected the failed MCC to abort the country download.")
            } catch {
                #expect(error.code == code)
            }
            #expect(stub.files == ["234.csv.gz", "235.csv.gz", "234.csv.gz", "235.csv.gz"])
            #expect(await store.installedCountries() == installed)
            #expect(try Data(contentsOf: file) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["GB.towers"])
        }
    }

    @Test func onlyFollowsAllowedHTTPSRedirectsWithoutCredentialHeaders() throws {
        let destination = try #require(URL(string: "https://opencellid.org/310.csv.gz?signature=a%2Bb%2Fc%3D"))
        let request = try #require(TowerArchiveDownload.redirectRequest(to: destination, token: "secret", redirects: 2))
        #expect(request.url == destination)
        #expect(request.httpMethod == "GET")
        #expect(request.allHTTPHeaderFields?.keys.sorted() == ["Accept-Encoding", "Cache-Control"])
        #expect(TowerArchiveDownload.redirectRequest(to: destination, token: "secret", redirects: 3) == nil)
        for url in [
            "http://opencellid.org/310.csv.gz",
            "https://opencellid.org.example.com/310.csv.gz",
            "https://notopencellid.org/310.csv.gz",
            "https://download.opencellid.org/310.csv.gz",
            "https://files.s3.amazonaws.com/310.csv.gz", "https://evilopencellid.org/310.csv.gz",
            "http://opencellid.org/310.csv.gz",
            "https://files.cloudfront.net/310.csv.gz",
            "https://other.net/310.csv.gz",
            "https://user@opencellid.org/310.csv.gz",
        ] {
            #expect(TowerArchiveDownload.redirectRequest(to: URL(string: url), token: "secret", redirects: 0) == nil)
        }
    }

    @Test(arguments: [
        "/secret/310.csv.gz", "/%2573ecret", "/archive?file=%25252573ecret", "/archive#%252573ecret",
        "/archive?token=unrelated", "/archive?file=310&Key=unrelated", "/archive?%252574oken=unrelated",
        "/archive?file=310%2526%256Bey%253Dunrelated", "/archive?file=310&KEY", "/archive%253Ftoken%253Dunrelated",
        "/archive?apikey=unrelated", "/archive?ApiKey=x",
    ])
    func rejectsCredentialsInAnyPartOfTrustedRedirect(_ suffix: String) {
        let url = URL(string: "https://opencellid.org\(suffix)")
        #expect(url != nil)
        #expect(TowerArchiveDownload.redirectRequest(to: url, token: "secret", redirects: 0) == nil)
    }

    @Test func refusesToSendACredentialBearingRedirect() async throws {
        try await withStore { store, stub, _ in
            try await store.setToken(stub.token)
            stub.set(.redirect("archive", credentials: stub.token), for: "234.csv.gz")
            stub.set(.http(200, TowerStub.fixture234), for: "archive")
            do throws(ParrotError) {
                try await store.download(countryCode: "GB") { _ in }
                Issue.record("Expected the credential-bearing redirect to be rejected.")
            } catch {
                #expect(error == OpenCellIDStore.rejectedRedirect)
            }
            #expect(stub.files == ["234.csv.gz"])
            #expect(await store.installedCountries().isEmpty)
        }
    }

    @Test(arguments: [3, 4])
    func limitsTheNumberOfRedirectsForOneArchive(_ hops: Int) async throws {
        try await withStore { store, stub, _ in
            try await store.setToken(stub.token)
            for hop in 0..<hops {
                let file = hop == 0 ? "234.csv.gz" : "hop\(hop)"
                let nextFile = hop + 1 == hops ? "archive" : "hop\(hop + 1)"
                stub.set(.redirect(nextFile), for: file)
            }
            stub.set(.http(200, TowerStub.fixture234), for: "archive")
            do throws(ParrotError) {
                try await store.download(countryCode: "GB") { _ in }
                #expect(hops == 3)
            } catch {
                #expect(hops == 4)
                #expect(error == OpenCellIDStore.rejectedRedirect)
            }
            let expected = ["234.csv.gz", "hop1", "hop2"] + (hops == 3 ? ["archive", "235.csv.gz"] : ["hop3"])
            #expect(stub.files == expected)
            #expect(stub.requests.allSatisfy {
                $0.value(forHTTPHeaderField: "Referer") == nil && $0.value(forHTTPHeaderField: "Authorization") == nil
                    && $0.value(forHTTPHeaderField: "Cookie") == nil
            })
        }
    }

    @Test(arguments: [
        (TowerStub.Response.json(200, #"{"lat":52.1,"lon":19.2}"#), nil as String?),
        (.json(200, #"{"error":"Cell not found","code":1}"#), nil),
        (.json(401, #"{"error":"API Key not known","code":2}"#), "tower_token"),
        (.json(429, #"{"error":"Daily limit exceeded for your API key","code":7}"#), "tower_api_limit"),
        (.json(403, #"{"error":"API access restricted","code":4}"#), "tower_api_access"),
        (.json(503, #"{"error":"Service unavailable"}"#), "tower_token_check")
    ])
    fileprivate func testsATokenWithOneLookupAndNoDownload(_ response: TowerStub.Response, _ code: String?) async throws {
        try await withStore { store, stub, _ in
            stub.set(response, for: "/cell/get")
            do throws(ParrotError) {
                try await store.testToken("  \(stub.token)\n")
                #expect(code == nil)
            } catch {
                #expect(error.code == code)
                #expect(!error.message.contains(stub.token))
            }
            #expect(stub.requests.map { $0.url?.path } == ["/cell/get"])
            #expect(stub.files.isEmpty)
            #expect(await !store.hasToken())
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
        case json(Int, String)
        case redirect(String, credentials: String? = nil)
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
        StubProtocol.registry.insert(script, for: script.downloadID)
    }

    deinit {
        session.invalidateAndCancel()
        StubProtocol.registry.remove(token)
        StubProtocol.registry.remove(script.downloadID)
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
        let downloadID = UUID().uuidString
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
            guard let url = request.url,
                  let requestID = TowerStub.query("download", in: request)
                    ?? TowerStub.query(url.path == "/cell/get" ? "key" : "token", in: request),
                  let script = Self.registry.script(for: requestID) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let file = TowerStub.query("type", in: request) == "mcc" ? TowerStub.query("file", in: request) : nil
            let response = script.lock.withLock {
                script.requests.append(request)
                return script.responses[file ?? url.path] ?? .failure(.resourceUnavailable)
            }
            switch response {
            case let .http(status, body):
                let type = body.starts(with: [0x1f, 0x8b]) ? "application/gzip" : "text/plain"
                sendHeaders(url, status: status, type: type, length: body.count)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            case let .json(status, json):
                let body = Data(json.utf8)
                sendHeaders(url, status: status, type: "application/json;charset=utf-8", length: body.count)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            case let .redirect(file, credentials):
                var destination = URLComponents(url: url, resolvingAgainstBaseURL: false)!
                destination.queryItems = [URLQueryItem(name: "download", value: script.downloadID),
                                          URLQueryItem(name: "type", value: "mcc"),
                                          URLQueryItem(name: "file", value: file)]
                if let credentials {
                    let encoded = credentials.utf8.map { String(format: "%%2525%02X", $0) }.joined()
                    destination.percentEncodedQuery = destination.percentEncodedQuery.map { $0 + "&signature=" + encoded }
                }
                let nextURL = destination.url!
                let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                               headerFields: ["Location": nextURL.absoluteString])!
                var nextRequest = URLRequest(url: nextURL)
                nextRequest.setValue(url.absoluteString, forHTTPHeaderField: "Referer")
                nextRequest.setValue(requestID, forHTTPHeaderField: "Authorization")
                nextRequest.setValue("provider=stub", forHTTPHeaderField: "Cookie")
                client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: response)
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
