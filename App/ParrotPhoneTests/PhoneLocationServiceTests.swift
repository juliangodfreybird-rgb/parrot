import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

@MainActor
@Suite struct PhoneLocationServiceTests {
    private let udid = PhoneLocationService.udid

    @Test func reportsOnlyThisIPhoneAndMapsSetup() async throws {
        let control = MockPhoneLocationControl(status: .notConnected)
        let service = PhoneLocationService(control: control)
        #expect(try await service.devices().isEmpty)
        #expect(try await !service.readiness(udid: udid).isReady)
        await #expect(throws: ParrotError(code: "setup_required", message: "Do this from Setup on this iPhone.")) {
            try await service.prepareDeveloperTools(udid: udid) { _ in }
        }
        await #expect(throws: ParrotError.self) {
            try await service.revealDeveloperModeOption(udid: "another-iphone")
        }
        control.status = .ready
        #expect(try await service.devices().map(\.udid) == [udid])
        #expect(try await service.readiness(udid: udid).isReady)
    }

    @Test func fenceDrainsSubmittedWriteAndRejectsStaleBinding() async throws {
        let control = ControlledLocation()
        let service = PhoneLocationService(control: control)
        let binding = try await service.bindRouteLocation(udid: udid)
        let suspended = Suspension()
        control.write = suspended
        let active = Task {
            try await service.setRouteLocation(spot, udid: udid, binding: binding, continuing: nil) { _ in }
        }
        await suspended.waitForEntry()
        var fenceEntered = false
        var fenceFinished = false
        let fence = Task {
            fenceEntered = true
            let result = await service.fenceLocationWrites(udid: udid, binding: binding)
            fenceFinished = true
            return result
        }
        #expect(await waitUntil { fenceEntered })
        let stale = Task {
            try await service.setRouteLocation(nearby, udid: udid, binding: binding, continuing: nil) { _ in
                Issue.record("A retired binding submitted a second write")
            }
        }
        #expect(!fenceFinished && control.writes == [spot])
        active.cancel()
        suspended.resume()
        _ = try await active.value
        #expect(await fence.value == .settled)
        await #expect(throws: ParrotError.self) { try await stale.value }
        #expect(control.location == spot && control.writes == [spot])
    }

    @Test func directWritesAndClearAreSerialized() async throws {
        let control = ControlledLocation()
        let service = PhoneLocationService(control: control)
        let suspended = Suspension()
        control.write = suspended
        let first = Task { try await service.setLocation(spot, udid: udid) }
        await suspended.waitForEntry()
        var secondEntered = false
        let second = Task {
            secondEntered = true
            return try await service.setLocation(nearby, udid: udid)
        }
        #expect(await waitUntil { secondEntered })
        var clearEntered = false
        let clear = Task {
            clearEntered = true
            try await service.clearLocation(udid: udid)
        }
        #expect(await waitUntil { clearEntered })
        #expect(control.writes == [spot] && control.clearCount == 0)
        suspended.resume()
        let firstSession = try await first.value
        let secondSession = try await second.value
        try await clear.value
        #expect(firstSession != secondSession && firstSession.generation == secondSession.generation)
        #expect(control.writes == [spot, nearby] && control.clearCount == 1 && control.location == nil)
        let nextSession = try await service.setLocation(spot, udid: udid)
        #expect(nextSession.generation != firstSession.generation)
    }

    @Test func failedSubmittedRouteFixLeavesFenceUncertainUntilClear() async throws {
        let control = ControlledLocation()
        let service = PhoneLocationService(control: control)
        let binding = try await service.bindRouteLocation(udid: udid)
        let first = try await service.setRouteLocation(spot, udid: udid, binding: binding, continuing: nil) { _ in }
        await #expect(throws: ParrotError.self) {
            try await service.setRouteLocation(nearby, udid: udid, binding: binding, continuing: binding.session) { _ in
                Issue.record("A stale prior fix submitted a write")
            }
        }
        await #expect(throws: ParrotError.self) {
            try await service.setRouteLocation(nearby, udid: udid, binding: binding, continuing: nil) { _ in
                Issue.record("A continuation without the prior fix submitted a write")
            }
        }
        #expect(control.writes == [spot])
        control.failSet = true
        await #expect(throws: ParrotError.self) {
            try await service.setRouteLocation(nearby, udid: udid, binding: binding, continuing: first) { _ in }
        }
        #expect(await service.fenceLocationWrites(udid: udid, binding: binding) == .locationUncertain)
        try await service.clearLocation(udid: udid)
        #expect(control.location == nil)
        #expect(await service.fenceLocationWrites(udid: udid, binding: binding) == .settled)
    }
}
