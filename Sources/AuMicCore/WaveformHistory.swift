/// A 100 ms peak bucket per column. Drawing follows the clock, even in silence.
/// Time-stamped slots expire naturally after a pause or a reduced refresh rate.
public struct WaveformHistory: Sendable {
    private struct Slot: Sendable {
        var tick = -1
        var peak: Float = 0
    }
    private static let count = 17
    private let origin: ContinuousClock.Instant
    private var slots = Array(repeating: Slot(), count: count + 1)

    public init(origin: ContinuousClock.Instant = .now) { self.origin = origin }

    private func milliseconds(_ time: ContinuousClock.Instant) -> Int {
        let delta = origin.duration(to: time).components
        return max(0, Int(delta.seconds) * 1000 + Int(delta.attoseconds / 1_000_000_000_000_000))
    }

    public mutating func add(_ value: Float, at time: ContinuousClock.Instant) {
        let tick = milliseconds(time) / 100
        let index = tick % slots.count
        let previous = slots[index].tick == tick ? slots[index].peak : 0
        slots[index] = Slot(tick: tick, peak: max(previous, min(1, value)))
    }

    private func sample(_ tick: Int) -> Float {
        guard tick >= 0 else { return 0 }
        let slot = slots[tick % slots.count]
        return slot.tick == tick ? slot.peak : 0
    }

    public func bars(at time: ContinuousClock.Instant) -> [Float] {
        let ms = milliseconds(time)
        let fraction = Float(ms % 100) / 100
        return (0..<Self.count).map { index in
            let tick = ms / 100 - Self.count + index
            let a = sample(tick)
            return a + (sample(tick + 1) - a) * fraction
        }
    }
}
