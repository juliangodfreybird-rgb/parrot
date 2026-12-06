import Foundation
import ParrotCore

enum PhoneConnectionStatus: Sendable, Equatable { case notConnected, ready }

/// The on-device engine boundary. The real implementation comes later.
@MainActor
protocol PhoneLocationControl: AnyObject {
    var status: PhoneConnectionStatus { get }
    func setLocation(_ c: Coordinate) async throws
    func clear() async throws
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
