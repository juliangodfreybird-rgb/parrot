import Foundation
import XCTest
@testable import ParrotPhone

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
        XCTAssertEqual(ParrotLog.safeMessage("37.80051, -122.45872 via 10.7.0.1"),
                       "37.80, -122.46 via 10.7.0.1")
    }

    private func makeLog(capacity: Int = 512 * 1024) -> (LogFile, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        return (LogFile(url: directory.appending(path: "parrot.log"), capacity: capacity), directory)
    }
}
