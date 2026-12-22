import Foundation
import AVFoundation
import CoreBluetooth
import Testing
@testable import AuMicCore

private func temp() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("AuMic-tests-\(UUID())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
}
private func request(_ body: Data = Data()) -> Data {
    Data("POST /v1/sessions HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
}
@Test func tcpEveryBoundary() throws {
    let body = Data((0..<200).map(UInt8.init)), raw = request(Data((0..<200).map(UInt8.init)))
    for boundary in 1..<raw.count {
        var parser = HTTPRequestParser()
        #expect(try parser.append(Data(raw.prefix(boundary))) == nil)
        let result = try parser.append(Data(raw.suffix(raw.count - boundary)))
        let parsed = try #require(result)
        #expect(parsed.body == body); #expect(parsed.path == "/v1/sessions")
    }
    var parser = HTTPRequestParser(); var parsed: HTTPRequest?
    for byte in raw { parsed = try parser.append(Data([byte])) }
    #expect(parsed?.body == body)
}
@Test func malformedHTTP() throws {
    for raw in ["POST / HTTP/1.1\r\n\r\n", "POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n", "POST / HTTP/1.1\r\nContent-Length: 90000\r\n\r\n", "POST / HTTP/1.1\r\nContent-Length: 0\r\nContent-Length: 1\r\n\r\n", "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"] {
        var parser = HTTPRequestParser()
        #expect(throws: ProtocolFailure.self) { try parser.append(Data(raw.utf8)) }
    }
    var parser = HTTPRequestParser()
    #expect(throws: ProtocolFailure.self) { try parser.append(Data(repeating: 65, count: 8193)) }
}
@Test func immediateStopTail() throws {
    var chunker = PCMChunker()
    let pcm = Data(repeating: 4, count: 19200 * 2) // 1.2s, not aligned to 500ms
    var chunks: [PCMChunk] = []
    for offset in stride(from: 0, to: pcm.count, by: 614) { chunks += try chunker.append(pcm.subdata(in: offset..<min(offset + 614, pcm.count))) }
    chunks += try chunker.append(Data(), final: true)
    #expect(chunks.map(\.frames) == [8000, 8000, 3200])
    #expect(chunks.map(\.startFrame) == [0, 8000, 16000])
    #expect(chunks.reduce(Data()) { $0 + $1.data } == pcm)
    #expect(chunker.totalFrames == 19200); #expect(chunker.finalSequence == 2)
}
@Test func shorterWiFiChunksPreserveTailAndOffsets() throws {
    var chunker = PCMChunker(milliseconds: 200)
    let pcm = Data((0..<14_400).map { UInt8(truncatingIfNeeded: $0) })
    let full = try chunker.append(pcm)
    let tail = try chunker.append(Data(), final: true)
    let chunks = full + tail
    #expect(full.count == 2)
    #expect(chunks.map(\.frames) == [3200, 3200, 800])
    #expect(chunks.map(\.startFrame) == [0, 3200, 6400])
    #expect(chunks.reduce(Data()) { $0 + $1.data } == pcm)
    #expect(chunker.finalSequence == 2)
}
@Test func queueIncludesInFlight() throws {
    var q = QueueBudget()
    for _ in 0..<6 { try q.reserve(8000) }
    #expect(q.frames == 48000)
    #expect(throws: ProtocolFailure.self) { try q.reserve(1) }
    #expect(throws: ProtocolFailure.self) { try q.reserve(Int.max) }
    q.release(8000); try q.reserve(3200)
    #expect(q.frames == 43200); #expect(q.highWater == 48000)
}
@Test func idempotencyMissingAndWAV() throws {
    let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
    let store = try SessionStore(directory: dir), key = UUID().uuidString
    let id = try store.create(key: key, spec: AudioSpec()).sessionID
    #expect(try store.create(key: key, spec: AudioSpec()).sessionID == id)
    #expect(throws: ProtocolFailure.self) { try store.create(key: UUID().uuidString, spec: AudioSpec()) }
    let data = Data(repeating: 42, count: 16000)
    #expect(throws: ProtocolFailure.self) { try store.append(id: id, sequence: 1, start: 8000, frames: 8000, body: data) }
    let first = try store.append(id: id, sequence: 0, start: 0, frames: 8000, body: data)
    #expect(try store.append(id: id, sequence: 0, start: 0, frames: 8000, body: data).totalFrames == first.totalFrames)
    #expect(throws: ProtocolFailure.self) { try store.append(id: id, sequence: 0, start: 0, frames: 8000, body: Data(repeating: 1, count: 16000)) }
    #expect(throws: ProtocolFailure.self) { try store.stop(id: id, request: StopRequest(finalSequence: 1, totalFrames: 16000)) }
    #expect(throws: ProtocolFailure.self) { try store.append(id: id, sequence: 1, start: 8000, frames: 8000, body: Data([1])) }
    let tail = Data(repeating: 12, count: 6400)
    _ = try store.append(id: id, sequence: 1, start: 8000, frames: 3200, body: tail)
    let stop = StopRequest(finalSequence: 1, totalFrames: 11200)
    #expect(try store.stop(id: id, request: stop).complete)
    #expect(try store.stop(id: id, request: stop).complete)
    #expect(throws: ProtocolFailure.self) { try store.append(id: id, sequence: 2, start: 11200, frames: 3200, body: tail) }
    #expect(throws: ProtocolFailure.self) { try store.stop(id: id, request: StopRequest(finalSequence: 0, totalFrames: 8000)) }
    let wav = try Data(contentsOf: URL(fileURLWithPath: store.snapshots[0].file))
    #expect(wav.count == 44 + 22400); #expect(wav.dropFirst(44) == data + tail)
    #expect(wav.prefix(4) == Data("RIFF".utf8)); #expect(wav.subdata(in: 24..<28) == Data([128, 62, 0, 0]))
}
@Test func abandonedAndRestart() throws {
    let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
    let store = try SessionStore(directory: dir)
    let id = try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID
    _ = try store.append(id: id, sequence: 0, start: 0, frames: 2, body: Data([1, 0, 2, 0]))
    let now = ContinuousClock.now
    store.expire(now: now.advanced(by: .seconds(CaptureLimits.receiverIdleSeconds - 1)))
    #expect(store.snapshots[0].state == "receiving")
    store.expire(now: now.advanced(by: .seconds(CaptureLimits.receiverIdleSeconds + 1)))
    #expect(store.snapshots[0].state == "failed")
    #expect(throws: ProtocolFailure.self) { try store.stop(id: id, request: StopRequest(finalSequence: 0, totalFrames: 2)) }
    let id2 = try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID
    _ = try SessionStore(directory: dir)
    let metadata = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: dir.appendingPathComponent("\(id2).json")))
    #expect(metadata.state == "failed"); #expect(metadata.error?.contains("退出") == true)
}
@Test(arguments: [16000.0, 44100.0, 48000.0]) func convertedSignalAndDrain(rate: Double) async throws {
    let converter = PCMConverter()
    var pcm = Data()
    let inputCount = Int(rate * 1.2)
    for offset in stride(from: 0, to: inputCount, by: 1024) {
        let signal = (offset..<min(offset + 1024, inputCount)).map { Float(0.3 * sin(2 * .pi * 440 * Double($0) / rate)) }
        pcm.append(try await converter.convert(AudioPacket(channels: [signal], sampleRate: rate)))
    }
    let before = pcm.count; pcm.append(try await converter.drain())
    #expect(pcm.count >= before)
    // Resampler priming may add a small pad, but must not truncate or alter speed.
    #expect(abs(pcm.count / 2 - 19200) <= 32)
    let samples: [Int16] = stride(from: 0, to: pcm.count, by: 2).map { Int16(bitPattern: UInt16(pcm[$0]) | UInt16(pcm[$0 + 1]) << 8) }
    let center = samples.dropFirst(100).dropLast(100)
    let crossings = zip(center, center.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
    let hz = Double(crossings) * 16000 / Double(center.count)
    #expect(abs(hz - 440) < 3)
    #expect(center.map { abs(Int($0)) }.max()! > 9000)
    #expect(samples.suffix(100).contains { abs(Int($0)) > 1000 })
}
@Test func changedInputFormatFails() async throws {
    let converter = PCMConverter()
    _ = try await converter.convert(AudioPacket(channels: [[Float](repeating: 0.1, count: 1024)], sampleRate: 48000))
    await #expect(throws: ProtocolFailure.self) { try await converter.convert(AudioPacket(channels: [[Float](repeating: 0.1, count: 1024)], sampleRate: 44100)) }
}

@Test func microphoneBuffersPreserveFirstAndLastFramesAndMeter() async throws {
    guard #available(macOS 27, *) else { return }
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
    let samples = try #require(input.floatChannelData)[0]
    let converter = PCMConverter()
    var pcm = Data()
    for (index, value) in [Float(0.25), 0, -0.25].enumerated() {
        input.frameLength = 1600
        for frame in 0..<1600 { samples[frame] = value }
        let block = try await converter.convertCapture(AVReadOnlyAudioPCMBuffer(copying: input))
        #expect(abs(block.peakDB - (index == 1 ? -120 : -12.0412)) < 0.01)
        pcm.append(block.pcm)
    }
    pcm.append(try await converter.drain())
    #expect(pcm.count == 9600)
    #expect(pcm.prefix(2) == Data([0, 32]))
    #expect(pcm[3200..<6400].allSatisfy { $0 == 0 })
    #expect(pcm.suffix(2) == Data([0, 224]))
}

@Test(arguments: [16000.0, 44100.0, 48000.0]) func onsetAndFinalBurstSurviveConversion(rate: Double) async throws {
    let converter = PCMConverter()
    let inputCount = Int(rate * 1.2)
    var pcm = Data()
    // Distinct voiced bursts at both boundaries, with silence between them.
    for offset in stride(from: 0, to: inputCount, by: Int(rate * 0.1)) {
        let signal = (offset..<min(offset + Int(rate * 0.1), inputCount)).map { index -> Float in
            let t = Double(index) / rate
            if t < 0.1 { return Float(0.25 * cos(2 * .pi * 440 * t)) }
            if t >= 1.1 { return Float(0.25 * cos(2 * .pi * 880 * t)) }
            return 0
        }
        pcm.append(try await converter.convert(AudioPacket(channels: [signal], sampleRate: rate)))
    }
    pcm.append(try await converter.drain())
    let samples: [Double] = stride(from: 0, to: pcm.count, by: 2).map {
        Double(Int16(bitPattern: UInt16(pcm[$0]) | UInt16(pcm[$0 + 1]) << 8)) / 32768
    }
    func rms(_ values: ArraySlice<Double>) -> Double { sqrt(values.reduce(0) { $0 + $1 * $1 } / Double(values.count)) }
    #expect(abs(samples.count - 19200) <= 32)
    #expect(rms(samples[0..<800]) > 0.12) // the first 50ms remains audible
    #expect(rms(samples[18400..<19200]) > 0.12) // final 50ms survives draining
    #expect(rms(samples[8000..<8800]) < 0.0001)
}

@Test func bluetoothSpeechPromptWaitsForAHealthyStartupQueue() {
    #expect(!BLEProgress.readyForSpeech(acknowledgedFrames: 0, queuedFrames: 1360))
    // Replay the first receipt and the following sample of the failed startup.
    #expect(!BLEProgress.readyForSpeech(acknowledgedFrames: 4020, queuedFrames: 21996))
    #expect(!BLEProgress.readyForSpeech(acknowledgedFrames: 4020, queuedFrames: 31601))
    #expect(BLEProgress.readyForSpeech(acknowledgedFrames: 4020, queuedFrames: 6030))
    #expect(BLEProgress.readyForSpeech(acknowledgedFrames: 24000, queuedFrames: 16000))
}

@Test func bluetoothPreparationRetriesOneTimeoutWithinOriginalDeadline() async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(12))
    var deadlines: [ContinuousClock.Instant] = []
    try await BLELinkPreparation.prepare(until: deadline) { attemptDeadline in
        deadlines.append(attemptDeadline)
        if deadlines.count == 1 { throw ProtocolFailure(504, "fixture discovery stalled") }
    }
    #expect(deadlines.count == 2)
    #expect(deadlines.first.map { $0 < deadline } == true)
    #expect(deadlines.last == deadline)
}

@Test func bluetoothPreparationRetriesSystemEncryptionTimeoutBeforeRecording() async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(12))
    var deadlines: [ContinuousClock.Instant] = []
    try await BLELinkPreparation.prepare(until: deadline) { attemptDeadline in
        deadlines.append(attemptDeadline)
        if deadlines.count == 1 {
            throw NSError(domain: CBErrorDomain, code: CBError.Code.encryptionTimedOut.rawValue)
        }
    }
    #expect(deadlines.count == 2)
    #expect(deadlines.last == deadline)
}

@Test(arguments: [CBError.Code.encryptionTimedOut.rawValue, CBError.Code.peerRemovedPairingInformation.rawValue])
func bluetoothPreparationBoundsSystemConnectionRetries(code: Int) async {
    var attempts = 0
    let expected = NSError(domain: CBErrorDomain, code: code)
    await #expect(throws: expected) {
        try await BLELinkPreparation.prepare(until: .now.advanced(by: .seconds(12))) { _ in
            attempts += 1
            throw expected
        }
    }
    #expect(attempts == (code == CBError.Code.encryptionTimedOut.rawValue ? 2 : 1))
}

@Test func bluetoothPreparationDoesNotRetryRejectionOrCancellation() async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(12))
    var rejectedAttempts = 0
    await #expect(throws: ProtocolFailure.self) {
        try await BLELinkPreparation.prepare(until: deadline) { _ in
            rejectedAttempts += 1
            throw ProtocolFailure(503, "fixture Bluetooth unavailable")
        }
    }
    #expect(rejectedAttempts == 1)

    var cancelledAttempts = 0
    await #expect(throws: CancellationError.self) {
        try await BLELinkPreparation.prepare(until: deadline) { _ in
            cancelledAttempts += 1
            throw CancellationError()
        }
    }
    #expect(cancelledAttempts == 1)
}

@Test func bluetoothPreparationStopsWhenSecondAttemptTimesOut() async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(12))
    var attempts = 0
    await #expect(throws: ProtocolFailure.self) {
        try await BLELinkPreparation.prepare(until: deadline) { _ in
            attempts += 1
            throw ProtocolFailure(504, "fixture discovery stalled twice")
        }
    }
    #expect(attempts == 2)
}
@Test func bluetoothStartupRequiresFreshSeparatedRoundTrips() {
    let start = ContinuousClock.now
    func time(_ ms: Int) -> ContinuousClock.Instant { start.advanced(by: .milliseconds(ms)) }
    var gate = BLEStartupReadiness()
    func beginProbe(_ ms: Int) -> Bool { gate.beginProbe(at: time(ms)) }

    #expect(beginProbe(0))
    #expect(!beginProbe(550))
    let slowRoundTrip = gate.receive(at: time(600), valid: true)
    #expect(slowRoundTrip == .milliseconds(600))
    #expect(!gate.isReady(at: time(600)))

    #expect(beginProbe(760))
    gate.receive(at: time(790), valid: true)
    #expect(!beginProbe(930))
    #expect(beginProbe(950))
    gate.receive(at: time(980), valid: false)
    #expect(!gate.isReady(at: time(980)))

    #expect(beginProbe(1140))
    gate.receive(at: time(1170), valid: true)
    #expect(!gate.isReady(at: time(1170)))
    #expect(beginProbe(1330))
    gate.receive(at: time(1360), valid: true)
    #expect(gate.isReady(at: time(1360)))
    #expect(!beginProbe(1590))
    #expect(beginProbe(1870))
    gate.receive(at: time(1900), valid: true)
    #expect(!gate.isReady(at: time(1900)))
}

@Test func draftSendRejectsExpiredAndAlteredCommands() throws {
    // The watch connection probe uses this deliberately invalid one-byte write.
    #expect(DraftSendCommand(Data([0]), token: "test-token") == nil)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let id = UUID()
    let packet = DraftSendCommand.make(token: "test-token", now: now, id: id)
    let accepted = try #require(DraftSendCommand(packet, token: "test-token", now: now))
    #expect(accepted.id == id)
    #expect(DraftSendCommand(packet, token: "other-token", now: now) == nil)
    #expect(DraftSendCommand(packet, token: "test-token", now: now.addingTimeInterval(5)) == nil)
    #expect(DraftSendCommand(packet, token: "test-token", now: now.addingTimeInterval(-3)) == nil)
    var tampered = packet
    tampered[0] ^= 1
    #expect(DraftSendCommand(tampered, token: "test-token", now: now) == nil)
}

@Test func standbyDoesNotDelayNormalStartsOrReplaceByAgeAlone() {
    let t = ContinuousClock.now
    var link = BLEStandbyHealth()
    link.didSubscribe(at: t)
    link.startRead(at: t)
    link.response(at: t.advanced(by: .milliseconds(100)))
    for offset in [2463, 3160, 3590, 4278, 6745, 9299, 13178, 17196, 29386, 30538, 125507] {
        let now = t.advanced(by: .milliseconds(offset))
        #expect(!link.needsReplacement(at: now))
        link.startRead(at: now)
        link.response(at: now.advanced(by: .milliseconds(142)))
        #expect(!link.needsReplacement(at: now.advanced(by: .seconds(1))))
    }
}

@Test func standbyDetectsSlowOutstandingReadBeforeTheRecordedTap() {
    let t = ContinuousClock.now
    var link = BLEStandbyHealth()
    link.didSubscribe(at: t)
    let wake = t.advanced(by: .seconds(124))
    link.startRead(at: wake)
    #expect(!link.needsReplacement(at: wake.advanced(by: .milliseconds(100))))
    #expect(link.needsReplacement(at: wake.advanced(by: .milliseconds(350))))
    #expect(link.needsReplacement(at: wake.advanced(by: .milliseconds(761))))
    link.response(at: wake.advanced(by: .milliseconds(900)))
    #expect(link.needsReplacement(at: wake.advanced(by: .seconds(1))))
    link.didSubscribe(at: wake.advanced(by: .seconds(2)))
    #expect(!link.needsReplacement(at: wake.advanced(by: .seconds(3))))
}

@Test func unresponsiveReplacementDoesNotCauseAReconnectLoop() {
    let t = ContinuousClock.now
    var link = BLEStandbyHealth()
    link.didSubscribe(at: t)
    for offset in [0, 4, 8, 12] {
        let poll = t.advanced(by: .seconds(offset))
        link.startRead(at: poll)
        #expect(!link.needsReplacement(at: poll.advanced(by: .seconds(1))))
    }
    link.startRead(at: t.advanced(by: .seconds(16)))
    link.response(at: t.advanced(by: .milliseconds(16055)))
    link.startRead(at: t.advanced(by: .seconds(19)))
    #expect(link.needsReplacement(at: t.advanced(by: .milliseconds(19600))))
}
