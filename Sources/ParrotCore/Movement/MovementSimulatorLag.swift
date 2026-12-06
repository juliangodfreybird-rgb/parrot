import Foundation

struct MovementSimulatorLag: Sendable {
    struct Spike: Equatable, Sendable {
        let start: Int
        let end: Int
    }

    private let expectedDuration: TimeInterval
    private let seed: UInt64
    private(set) var pass: UInt64?
    private var spikes: ArraySlice<Spike> = []
    private var frozen: Coordinate?
    private var lastStart: Int?
    private var recovery: (tick: Int, coordinate: Coordinate)?
    private var useRecoveryDuringSignalHold = false

    init(expectedDuration: TimeInterval, seed: UInt64) {
        self.expectedDuration = expectedDuration
        self.seed = seed
    }

    mutating func startPass(_ pass: UInt64, at tick: Int, earliestArrival: TimeInterval) {
        self.pass = pass
        spikes = Self.schedule(expectedDuration: expectedDuration, earliestArrival: earliestArrival,
                               seed: seed, pass: pass, startTick: tick, previousStart: lastStart)[...]
    }

    static func schedule(expectedDuration: TimeInterval, earliestArrival: TimeInterval, seed: UInt64,
                         pass: UInt64, startTick: Int = 0, previousStart: Int? = nil) -> [Spike] {
        let margin = 60
        let spacing = 180
        let longestHold = 16
        guard expectedDuration.isFinite, earliestArrival.isFinite,
              expectedDuration >= 600, earliestArrival >= Double(2 * margin + longestHold),
              earliestArrival < Double(Int.max - startTick) else { return [] }
        let latestStart = Int(earliestArrival.rounded(.down)) - margin - longestHold
        let firstStart = max(margin, previousStart.map { spacing - (startTick - $0) } ?? 0)
        guard latestStart >= firstStart else { return [] }
        let capacity = (latestStart - firstStart) / spacing + 1
        let count = Int(min((expectedDuration / 600).rounded(.down), Double(capacity)))
        let slack = latestStart - firstStart - (count - 1) * spacing
        var random = SplitMix64(state: seed ^ 0xA0761D6478BD642F ^ (pass &* 0xE7037ED1A0B428DB))
        // Split the extra time into windows so starts stay spread out and every
        // pair of consecutive starts is at least three minutes apart.
        return (0..<count).map { index in
            let lower = Double(index) * Double(slack) / Double(count)
            let upper = Double(index + 1) * Double(slack) / Double(count)
            let jitter = Int(lower + (upper - lower) * random.uniform())
            let start = startTick + firstStart + index * spacing + jitter
            return Spike(start: start, end: start + min(16, random.interval(11...16)))
        }
    }

    mutating func recoverIfNeeded(at tick: Int, onPath: Coordinate, signalHolding: Bool, passEnded: Bool) {
        if !signalHolding { useRecoveryDuringSignalHold = false }
        guard frozen != nil, let spike = spikes.first, tick >= spike.end || passEnded else { return }
        recovery = (tick, onPath)
        useRecoveryDuringSignalHold = signalHolding
        frozen = nil
        spikes.removeFirst()
    }

    mutating func freezeIfNeeded(at tick: Int, coordinate: Coordinate) {
        guard spikes.first?.start == tick else { return }
        frozen = coordinate
        lastStart = tick
    }

    func heldFix(at elapsed: TimeInterval) -> Coordinate? {
        guard let spike = spikes.first, elapsed > Double(spike.start) + 1e-10 else { return nil }
        return frozen
    }

    func recoveredFix(at elapsed: TimeInterval) -> Coordinate? {
        guard let recovery, abs(elapsed - Double(recovery.tick)) <= 1e-10 else { return nil }
        return recovery.coordinate
    }

    func signalFix(_ ordinaryFix: Coordinate) -> Coordinate {
        useRecoveryDuringSignalHold ? recovery?.coordinate ?? ordinaryFix : ordinaryFix
    }
}
