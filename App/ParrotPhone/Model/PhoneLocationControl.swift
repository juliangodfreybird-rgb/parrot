import Foundation
import ParrotCore

enum PhoneConnectionStatus: Sendable, Equatable { case notConnected, ready }

/// The on-device location engine boundary.
@MainActor
protocol PhoneLocationControl: AnyObject {
    var status: PhoneConnectionStatus { get }
    var setupMessage: String? { get }
    var isTestingConnection: Bool { get }
    var developerModeEnabled: Bool? { get }
    func setLocation(_ c: Coordinate) async throws
    func setRouteLocation(_ c: Coordinate) async throws
    func clear() async throws
    func resendTick(at coordinate: Coordinate) async throws
    func testConnection() async -> PhoneConnectionStatus
    func redownloadDeveloperImage(progress: @escaping DDIDownloader.Progress) async throws
    func deleteDeveloperImage() async throws
}

extension PhoneLocationControl {
    var setupMessage: String? { nil }
    var isTestingConnection: Bool { false }
    var developerModeEnabled: Bool? { status == .ready ? true : nil }

    func setRouteLocation(_ c: Coordinate) async throws { try await setLocation(c) }

    func resendTick(at coordinate: Coordinate) async throws {
        try await setLocation(coordinate)
    }

    func testConnection() async -> PhoneConnectionStatus { status }

    func redownloadDeveloperImage(progress: @escaping DDIDownloader.Progress) async throws {
        try await DDIDownloader.shared.download(force: true, progress: progress)
    }

    func deleteDeveloperImage() async throws {
        try await DDIDownloader.shared.delete()
    }
}

@MainActor
final class MockPhoneLocationControl: PhoneLocationControl {
    var status: PhoneConnectionStatus
    private(set) var lastLocation: Coordinate?
    private(set) var setCount = 0
    private(set) var clearCount = 0
    init(status: PhoneConnectionStatus = .ready) { self.status = status }
    func setLocation(_ c: Coordinate) async throws { lastLocation = c; setCount += 1 }
    func clear() async throws { lastLocation = nil; clearCount += 1 }
}
