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

    mutating func startPass(_ pass: UInt64, at tick: Int, earliestArrival: TimeInterval,
                            signalAt: ((Int) -> SignalLevel)?) {
        self.pass = pass
        spikes = Self.schedule(expectedDuration: expectedDuration, earliestArrival: earliestArrival,
                               seed: seed, pass: pass, startTick: tick, previousStart: lastStart,
                               signalAt: signalAt)[...]
    }

    static func schedule(expectedDuration: TimeInterval, earliestArrival: TimeInterval, seed: UInt64,
                         pass: UInt64, startTick: Int = 0, previousStart: Int? = nil,
                         signalAt: ((Int) -> SignalLevel)? = nil) -> [Spike] {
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
        var random = SplitMix64(state: seed ^ 0xA0761D6478BD642F ^ (pass &* 0xE7037ED1A0B428DB))
        var windows = [firstStart...latestStart]
        var slots = capacity
        var spikes: [Spike] = []
        for remaining in stride(from: count, through: 1, by: -1) {
            let available = windows.reduce(0) { $0 + $1.count }
            var index = 0
            var start = firstStart
            // Sample available seconds with rejection by signal weight. Keep enough
            // room for the remaining spikes even when a pass is tightly packed.
            for _ in 0..<32 {
                var offset = min(available - 1, Int(random.uniform() * Double(available)))
                index = 0
                while offset >= windows[index].count {
                    offset -= windows[index].count
                    index += 1
                }
                let window = windows[index]
                let candidate = window.lowerBound + offset
                let before = offset / spacing
                let after = (window.upperBound - candidate) / spacing
                let windowSlots = (window.count - 1) / spacing + 1
                if slots - windowSlots + before + after >= remaining - 1,
                   signalAt.map({ random.uniform() * 4 < weight(for: $0(candidate)) }) ?? true {
                    start = candidate
                    break
                }
                // The window's first second always leaves the rest of its capacity available.
                start = window.lowerBound
            }

            let window = windows.remove(at: index)
            let before = start - window.lowerBound
            let after = window.upperBound - start
            slots += before / spacing + after / spacing - ((window.count - 1) / spacing + 1)
            if before >= spacing { windows.append(window.lowerBound...(start - spacing)) }
            if after >= spacing { windows.append((start + spacing)...window.upperBound) }

            let tick = startTick + start
            spikes.append(Spike(start: tick, end: tick + min(longestHold, random.interval(11...16))))
        }
        return spikes.sorted { $0.start < $1.start }
    }

    private static func weight(for signal: SignalLevel) -> Double {
        switch signal {
        case .one: 4
        case .two: 2.5
        case .three: 1.5
        case .four: 1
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
        guard frozen == nil, let spike = spikes.first, tick >= spike.start,
              lastStart.map({ tick - $0 >= 180 }) ?? true else { return }
        // Keep the full hold when a phone write delays the scheduled start.
        spikes[spikes.startIndex] = Spike(start: tick, end: tick + (spike.end - spike.start))
        frozen = coordinate
        lastStart = tick
    }

    func heldFix(at elapsed: TimeInterval, includingStart: Bool) -> Coordinate? {
        guard let spike = spikes.first,
              includingStart || elapsed > Double(spike.start) + 1e-10 else { return nil }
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
