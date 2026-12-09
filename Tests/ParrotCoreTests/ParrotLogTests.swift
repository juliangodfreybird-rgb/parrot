import Foundation
import XCTest
@testable import ParrotCore

final class ParrotLogTests: XCTestCase {
    func testRolloverPreservesNewestCompleteEntries() throws {
        let (file, directory) = makeLog(capacity: 1024)
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<100 {
            try file.append("Entry \(index)", category: .connection, level: .info, at: .now)
            XCTAssertLessThanOrEqual(try file.size(), 1024)
        }
        let data = try file.snapshot(header: "Test header")
        XCTAssertLessThanOrEqual(data.count - "Test header\n\n".utf8.count, 1024)
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").dropFirst()
        let entries = try lines.map { line in
            XCTAssertTrue(line.contains(" [info] [connection] Entry "))
            return try XCTUnwrap(Int(line.split(separator: " ").last ?? ""))
        }
        XCTAssertFalse(entries.contains(0))
        XCTAssertEqual(entries.last, 99)
        XCTAssertEqual(entries, Array((entries.first ?? 99)...99))
    }

    @MainActor func testConcurrentWritesRemainComplete() async throws {
        let (file, directory) = makeLog()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<250 {
                group.addTask {
                    try file.append("Concurrent \(index)", category: .location, level: .info, at: .now)
                }
            }
            try await group.waitForAll()
        }
        let data = try file.snapshot(header: "Test header")
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").dropFirst()
        XCTAssertEqual(lines.count, 250)
        let entries = try lines.map { line in
            XCTAssertTrue(line.contains(" [info] [location] Concurrent "))
            return try XCTUnwrap(Int(line.split(separator: " ").last ?? ""))
        }
        XCTAssertEqual(Set(entries), Set(0..<250))
    }

    func testPairingPayloadIsRejectedBeforeWriting() throws {
        let (file, directory) = makeLog()
        defer { try? FileManager.default.removeItem(at: directory) }
        for payload in [
            "<plist><dict><key>HostPrivateKey</key><data>secret</data></dict></plist>",
            "private_key: secret",
            "-----BEGIN CERTIFICATE----- secret",
        ] {
            XCTAssertNil(ParrotLog.safeMessage(payload))
            try file.append(payload, category: .pairing, level: .error, at: .now)
        }
        XCTAssertEqual(try file.size(), 0)
        let data = try file.snapshot(header: "Test header")
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "Test header\n\n")
    }

    func testPreciseDecimalsAreRoundedBeforePunctuation() {
        XCTAssertEqual(ParrotLog.safeMessage("Fix at 37.774901. Retry (-122.45872), via 10.7.0.1."),
                       "Fix at 37.775. Retry (-122.459), via 10.7.0.1.")
        XCTAssertEqual(ParrotLog.safeMessage("Offsets: +0.12349, 0.123, 1234.56789!"),
                       "Offsets: 0.123, 0.123, 1234.568!")
    }

    func testIdentifiersAreRedactedWithoutDroppingErrorDetails() {
        for identifier in [
            "0123456789aBcDeF",
            String(repeating: "ab", count: 32),
            "d80fae91-ec31-4cf8-a60e-267b66bcdef0",
            "QWxhZGRpbjpvcGVuIHNl",
            "QWxhZGRpbjpvcGVuIHNl+/8=",
            "QWxhZGRpbjpvcGVuIHNl-_8",
            "00008140-000A1B2C3D4E5F60",
        ] {
            XCTAssertEqual(ParrotLog.safeMessage("Tunnel failed for (\(identifier)): connection refused"),
                           "Tunnel failed for ([redacted]): connection refused")
        }
        XCTAssertEqual(ParrotLog.safeMessage("Tunnel error 0123456789abcde"), "Tunnel error 0123456789abcde")
    }

    private func makeLog(capacity: Int = 512 * 1024) -> (LogFile, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        return (LogFile(url: directory.appending(path: "parrot.log"), capacity: capacity), directory)
    }
}

private final class LogCapture: @unchecked Sendable {
    struct Entry {
        let category: ParrotLog.Category
        let level: ParrotLog.Level
        let message: String
    }

    private let lock = NSLock()
    private var storage: [Entry] = []
    var entries: [Entry] { lock.withLock { storage } }

    func append(_ category: ParrotLog.Category, _ level: ParrotLog.Level, _ message: String) {
        lock.withLock { storage.append(Entry(category: category, level: level, message: message)) }
    }
}

extension ParrotLogTests {
    @MainActor func testOverpassReportsBanWithHTTPErrorOrJSONRemark() async throws {
        for status in [403, 200] {
            let capture = LogCapture()
            let source = RoutePlanningConsent.streetTestConsent().source { request in
                let url = try XCTUnwrap(request.url)
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status,
                                                            httpVersion: nil, headerFields: nil))
                let text = status == 403 ? "<html><p>Your client is permanently banned.</p></html>"
                    : #"{"remark":"Your client is permanently banned.","elements":[]}"#
                return (Data(text.utf8), response)
            }
            let lookup = try XCTUnwrap(source.lookup())
            let result = await ParrotLog.$sink.withValue(capture.append) {
                await lookup.fetch(StreetRequest(center: wanderCenter, radius: 150, mode: .walk))
            }
            XCTAssertNil(result)
            XCTAssertTrue(capture.entries.contains {
                $0.category == .network && $0.level == .error
                    && $0.message.contains("overpass-api.de") && $0.message.contains("status=\(status)")
                    && $0.message.contains("permanently banned")
            })
        }
    }

    func testTownStartTooFarIsLogged() throws {
        let capture = LogCapture()
        let area = WanderArea(center: wanderCenter, radiusMeters: 150, startPoint: wanderPoint(2_000, 0))
        try ParrotLog.$sink.withValue(capture.append) {
            XCTAssertThrowsError(try TownWander(area: area, settings: MovementSettings(), seed: 1,
                                                start: .now, signal: nil))
        }
        XCTAssertTrue(capture.entries.contains {
            $0.category == .wander && $0.level == .error && $0.message.contains("wander_start_too_far")
        })
    }

    func testCredentialsAndEmailAreRedacted() throws {
        let safe = try XCTUnwrap(ParrotLog.safeMessage(
            "user@example.com password=hunter2 token: short-token serial=AB12345 test 37.123456"
        ))
        for secret in ["user@example.com", "hunter2", "short-token", "AB12345", "37.123456"] {
            XCTAssertFalse(safe.contains(secret))
        }
        XCTAssertTrue(safe.contains("37.123"))
    }
}

extension ParrotLogTests {
    func testActivityLogDisablesFileWritesAndResumesWithTransitionLines() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "activity.log")
        ParrotLog.configure(fileURL: url, fileLoggingEnabled: false)
        defer { ParrotLog.resetFileConfiguration() }
        let file = try XCTUnwrap(ParrotLog.file)
        ParrotLog.write(.lifecycle, "Hidden startup")
        XCTAssertEqual(try file.size(), 0)

        ParrotLog.isFileLoggingEnabled = true
        ParrotLog.write(.ui, "Visible before disabling")
        ParrotLog.isFileLoggingEnabled = false
        let disabledSnapshot = try file.snapshot(header: "Header")
        XCTAssertTrue(String(decoding: disabledSnapshot, as: UTF8.self).hasSuffix("Activity log turned off\n"))
        ParrotLog.write(.ui, "Hidden while disabled", level: .error)
        XCTAssertEqual(try file.snapshot(header: "Header"), disabledSnapshot)

        try file.clear()
        ParrotLog.write(.ui, "Hidden after clearing")
        XCTAssertEqual(try file.size(), 0)
        ParrotLog.isFileLoggingEnabled = true
        ParrotLog.write(.ui, "Visible after enabling")
        let resumed = String(decoding: try file.snapshot(header: "Header"), as: UTF8.self)
        XCTAssertTrue(resumed.contains("Activity log turned on"))
        XCTAssertTrue(resumed.hasSuffix("Visible after enabling\n"))
        XCTAssertFalse(resumed.contains("Hidden"))
    }
}
