import Testing
@testable import AuMicCore

@Test func waveformMovesWithTimeEvenWhenInputIsConstantOrMissing() {
    let start = ContinuousClock.now
    var history = WaveformHistory(origin: start)
    history.add(1, at: start)
    history.add(0, at: start + .milliseconds(100))
    history.add(0, at: start + .milliseconds(200))
    #expect(history.bars(at: start + .milliseconds(100))[16] == 1)
    let between = history.bars(at: start + .milliseconds(150))
    #expect(between[15] == 0.5 && between[16] == 0.5)
    #expect(history.bars(at: start + .milliseconds(300))[14] == 1)
    #expect(history.bars(at: start + .seconds(2)) == Array(repeating: Float(0), count: 17))
}

@Test func shortPeaksAndRepeatedSamplesOccupyRealTimeSlots() {
    let start = ContinuousClock.now
    var history = WaveformHistory(origin: start)
    history.add(0.1, at: start)
    history.add(0.8, at: start + .milliseconds(70))
    history.add(0.8, at: start + .milliseconds(110))
    history.add(0.3, at: start + .milliseconds(180))
    #expect(Array(history.bars(at: start + .milliseconds(200)).suffix(2)) == [0.8, 0.8])
    history.add(0.4, at: start + .seconds(10))
    let latest = history.bars(at: start + .milliseconds(10100))
    #expect(latest.dropLast().allSatisfy { $0 == 0 } && latest.last == 0.4)
}
