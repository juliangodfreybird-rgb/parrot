import Foundation

/// Moves from A to B, reporting each position. Returns on arrival; throws CancellationError if stopped.
@MainActor
protocol DriveSimulator: AnyObject {
    func drive(from: Coordinate, to: Coordinate, update: @MainActor (Coordinate) async -> Void) async throws
    /// Rough trip time in seconds, for the confirmation text.
    func estimatedSeconds(from: Coordinate, to: Coordinate) -> Double
}

/// Stub: straight line at a steady speed. Real road routing comes later.
@MainActor
final class StraightLineDriver: DriveSimulator {
    let speed: Double
    let tick: Double
    init(speed: Double = 25, tick: Double = 1) { self.speed = speed; self.tick = tick }

    func estimatedSeconds(from: Coordinate, to: Coordinate) -> Double { from.distance(to: to) / speed }

    func drive(from: Coordinate, to: Coordinate, update: @MainActor (Coordinate) async -> Void) async throws {
        let steps = max(1, Int((from.distance(to: to) / (speed * tick)).rounded(.up)))
        for i in 1...steps {
            try await Task.sleep(for: .seconds(tick))
            try Task.checkCancellation()
            await update(from.interpolated(to: to, fraction: Double(i) / Double(steps)))
        }
    }
}
