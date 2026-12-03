import Foundation
import Testing
@testable import AuMicReceiver
import AuMicCore

struct BLEAudioRecordingTests {
    @Test(arguments: [false, true])
    func lostNotificationsReachTheThreeSecondLimitOnlyWithoutReads(fallback: Bool) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SessionStore(directory: directory)
        let id = try store.create(key: UUID().uuidString, spec: AudioSpec(), transport: .bluetooth, saveRecording: false).sessionID
        let recording = BLEAudioRecording(file: directory.appendingPathComponent(id + ".wav"),
                                          sink: BLESessionSink(store: store, id: id), saveDiagnostics: false)
        var progress = BLEProgress()
        let start = ContinuousClock.now
        progress.beginWaiting(at: start)
        let quantum = 1600
        let pcm = Data(repeating: 0, count: quantum * 2)
        var sent = 0
        var reads = 0
        for step in 0..<100 {
            let now = start.advanced(by: .milliseconds(step * 100))
            // Deliberately drop every notification. The Mac still receives every frame sent.
            if fallback && progress.shouldRead(at: now) {
                let reply = try BLEAudioWire.read(recording.progressPacket())
                #expect(reply.kind == .progress)
                try progress.receive(reply.value, sent: sent, at: now)
                reads += 1
            }
            if sent + quantum - progress.acknowledgedFrames > CaptureLimits.queuedFrames { break }
            try recording.append(offset: sent, payload: pcm)
            sent += quantum
        }
        #expect(sent == (fallback ? 160_000 : 48_000))
        #expect(recording.metrics.frames == sent)
        if fallback {
            #expect(reads > 0)
            let confirmed = progress.acknowledgedFrames
            try progress.receive(confirmed - 1, sent: sent, at: start.advanced(by: .seconds(10)))
            #expect(progress.acknowledgedFrames == confirmed)
            #expect(throws: ProtocolFailure.self) { try progress.receive(sent + 1, sent: sent, at: start) }
        }
    }
    @Test func completionKeepsOldAcknowledgementAndOptionallyCarriesExactSessionID() throws {
        let id = "AABBCCDD-EEFF-1234-8000-001122334455"
        let packet = try BLEAudioWire.read(BLEAudioWire.packet(.complete, 800, payload: BLEAudioWire.sessionPayload(id)))
        #expect(packet.kind == .complete && packet.value == 800)
        #expect(BLEAudioWire.sessionID(from: packet.payload) == id)
        let old = try BLEAudioWire.read(BLEAudioWire.packet(.complete, 800))
        #expect(old.kind == .complete && old.value == 800)
        #expect(BLEAudioWire.sessionID(from: old.payload) == nil)
        #expect(throws: ProtocolFailure.self) { try BLEAudioWire.read(Data([2, 0, 0, 0, 0, 1, 0])) }
    }
    private func makeStandaloneRecording(in directory: URL) throws -> BLEAudioRecording {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("recording.wav")
        return BLEAudioRecording(file: file, sink: try WAVConsumer(url: file))
    }

    @Test func bluetoothCanFinishWithoutSavingDiagnostics() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SessionStore(directory: directory)
        let id = try store.create(key: UUID().uuidString, spec: AudioSpec(), transport: .bluetooth, saveRecording: false).sessionID
        let recording = BLEAudioRecording(file: directory.appendingPathComponent(id + ".wav"),
                                          sink: BLESessionSink(store: store, id: id), saveDiagnostics: false)
        try recording.append(offset: 0, payload: Data([1, 0, 2, 0]))
        #expect(throws: ProtocolFailure.self) {
            try store.append(id: id, sequence: 1, start: 2, frames: 1, body: Data([3, 0]))
        }
        try recording.markStopped(offset: 2)
        try recording.append(offset: 2, payload: Data([3, 0]))
        try recording.finish(expectedFrames: 3, peakQueueFrames: 0, watchElapsedMS: 1)
        let snapshot = try #require(store.snapshots.first)
        #expect(snapshot.state == "complete")
        #expect(snapshot.frames == 3 && snapshot.chunks == 2 && snapshot.transport == .bluetooth)
        #expect(snapshot.file.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func bluetoothPlaysPacketsAndDrainsAfterDisconnect() throws {
        final class Output: PCMConsumer {
            var pcm = Data()
            var finished = 0
            var cancelled = 0
            func append(_ chunk: PCMChunk) throws { pcm.append(chunk.data) }
            func finish() throws { finished += 1 }
            func cancel() { cancelled += 1 }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = Output()
        let store = try SessionStore(directory: directory, consumerFactory: { _ in output })
        let id = try store.create(key: UUID().uuidString, spec: AudioSpec(), transport: .bluetooth).sessionID
        let sink = BLESessionSink(store: store, id: id)
        let recording = BLEAudioRecording(file: directory.appendingPathComponent(id + ".wav"), sink: sink,
                                          endIncomplete: sink.endIncomplete(reason:audio:))
        let pcm = Data([1, 0, 2, 0])
        try recording.append(offset: 0, payload: pcm)
        #expect(output.pcm == pcm)
        #expect(store.snapshots.first?.frames == 2)
        recording.fail("断线", audio: .drain)
        recording.fail("重复断线", audio: .drain)
        #expect(output.pcm == pcm)
        #expect(output.finished == 1 && output.cancelled == 0)
        #expect(!recording.metrics.complete)
        let snapshot = try #require(store.snapshots.first)
        #expect(snapshot.state == "failed" && snapshot.error == "断线")
        #expect(try Data(contentsOf: URL(fileURLWithPath: snapshot.file)).dropFirst(44) == pcm)
    }

    @Test func liveBluetoothFeedsSharedOutputBeforeStopAndPreservesLongTail() throws {
        final class Output: PCMConsumer {
            var bytes = Data()
            var finished = false
            func append(_ chunk: PCMChunk) throws { bytes.append(chunk.data) }
            func finish() throws { finished = true }
            func cancel() {}
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = Output()
        let store = try SessionStore(directory: directory, consumerFactory: { _ in output })
        let id = try store.create(key: UUID().uuidString, spec: AudioSpec(), transport: .bluetooth).sessionID
        let recording = BLEAudioRecording(file: directory.appendingPathComponent(id + ".wav"),
                                          sink: BLESessionSink(store: store, id: id))
        let block = Data(repeating: 0, count: 2_000)
        var encoder = BLEADPCM.Encoder()
        let payload = try encoder.encode(block)
        for index in 0..<1_001 {
            try recording.append(offset: index * 1_000, payload: payload, compressed: true)
        }
        #expect(output.bytes.count == 2_002_000)
        #expect(!output.finished)
        try recording.markStopped(offset: 1_001_000)
        try recording.append(offset: 1_001_000, payload: encoder.encode(Data([7, 0])), compressed: true)
        #expect(output.bytes.count == 2_002_002)
        try recording.finish(expectedFrames: 1_001_001, peakQueueFrames: 0, watchElapsedMS: 0)
        #expect(output.finished)
        #expect(output.bytes.count == 2_002_002)
        #expect(try Data(contentsOf: recording.file).dropFirst(44) == output.bytes)
    }

    @Test func bluetoothStartsDictationOnlyAfterValidAudio() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SessionStore(directory: directory)
        var toggles = 0
        let link = DictationLink { toggles += 1 }
        try link.arm()

        func begin() throws -> (String, BLEAudioRecording) {
            let id = try store.create(key: UUID().uuidString, spec: AudioSpec(), transport: .bluetooth).sessionID
            let sink = BLESessionSink(store: store, id: id) { try link.start(id: id) }
            return (id, BLEAudioRecording(file: directory.appendingPathComponent(id + ".wav"), sink: sink))
        }

        let (failedID, failed) = try begin()
        #expect(throws: ProtocolFailure.self) { try failed.append(offset: 2, payload: Data([1, 0])) }
        failed.fail("蓝牙握手中断")
        link.failed(id: failedID)
        #expect(toggles == 0)
        #expect(link.state == .armed)

        let (id, recording) = try begin()
        try recording.append(offset: 0, payload: Data([1, 0]))
        try recording.append(offset: 1, payload: Data([2, 0]))
        #expect(toggles == 1)
        link.drained(id: id)
        #expect(toggles == 1)
        try recording.markStopped(offset: 2)
        try recording.finish(expectedFrames: 2, peakQueueFrames: 0, watchElapsedMS: 0)
        link.uploaded(id: id)
        link.drained(id: id)
        #expect(toggles == 2)
    }

    @Test func interruptedBluetoothAllowsNextRecording() throws {
        final class Output: PCMConsumer {
            var cancelled = false
            func append(_ chunk: PCMChunk) throws {}
            func finish() throws {}
            func cancel() { cancelled = true }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = Output()
        let store = try SessionStore(directory: directory, consumerFactory: { _ in output })
        let id = try store.create(key: UUID().uuidString, spec: AudioSpec(), transport: .bluetooth).sessionID
        let recording = BLEAudioRecording(file: directory.appendingPathComponent(id + ".wav"),
                                          sink: BLESessionSink(store: store, id: id))
        let pcm = Data(repeating: 1, count: 8000)
        try recording.append(offset: 0, payload: pcm)
        #expect(throws: ProtocolFailure.self) {
            try recording.append(offset: 4001, payload: Data([2, 0]))
        }
        recording.fail("蓝牙中断")
        #expect(output.cancelled)
        #expect(store.snapshots.first?.state == "failed")

        let nextID = try store.create(key: UUID().uuidString, spec: AudioSpec(), transport: .bluetooth).sessionID
        let next = BLEAudioRecording(file: directory.appendingPathComponent(nextID + ".wav"),
                                      sink: BLESessionSink(store: store, id: nextID))
        try next.append(offset: 0, payload: pcm)
        try next.markStopped(offset: 4000)
        try next.finish(expectedFrames: 4000, peakQueueFrames: 0, watchElapsedMS: 0)
        #expect(store.snapshots.first { $0.sessionID == nextID }?.state == "complete")
        #expect(try Data(contentsOf: next.file).dropFirst(44) == pcm)
    }

    @Test func adpcmUsesIMANibblesAndRejectsTruncatedBlocks() throws {
        var encoder = BLEADPCM.Encoder()
        let pcm = Data([0, 0, 1, 0, 2, 0, 254, 255, 0, 0])
        let encoded = try encoder.encode(pcm)
        #expect(encoded == Data([5, 0, 0, 0, 0, 0x11, 0x1b]))
        #expect(try BLEADPCM.decode(encoded) == Data([0, 0, 1, 0, 2, 0, 254, 255, 255, 255]))
        #expect(throws: ProtocolFailure.self) { try BLEADPCM.decode(encoded.dropLast()) }
        #expect(BLEADPCM.frameCapacity(bytes: 14) == 19)
    }

    @Test func tenSecondADPCMRecordingKeepsOffsetsTailAndSpeechBandSignal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = try makeStandaloneRecording(in: directory)
        var encoder = BLEADPCM.Encoder()
        let total = 160_000
        let capacity = BLEADPCM.frameCapacity(bytes: 504)
        var source = Data(capacity: total * 2)
        for frame in 0..<total {
            let sample = Int16(12_000 * sin(2 * .pi * 440 * Double(frame) / 16_000))
            let value = UInt16(bitPattern: sample)
            source.append(UInt8(truncatingIfNeeded: value))
            source.append(UInt8(value >> 8))
        }

        var offset = 0
        var bytesOnWire = 0
        while offset < total {
            let end = min(offset + capacity, total)
            let compressed = try encoder.encode(source[(offset * 2)..<(end * 2)])
            let data = BLEAudioWire.packet(.adpcm, offset, payload: compressed)
            let packet = try BLEAudioWire.read(data)
            #expect(packet.kind == .adpcm)
            #expect(data.count <= 509)
            try recording.append(offset: packet.value, payload: packet.payload, compressed: true)
            bytesOnWire += data.count
            offset = end
            if recording.metrics.framesAtStop == nil, offset >= 144_000 { try recording.markStopped(offset: offset) }
        }
        try recording.finish(expectedFrames: total, peakQueueFrames: 2500, watchElapsedMS: 13)
        #expect(recording.metrics.complete)
        #expect(recording.metrics.codec == "ima-adpcm")
        #expect(recording.metrics.frames == total)
        #expect(bytesOnWire < 83_000)
        let wav = try Data(contentsOf: recording.file)
        #expect(wav.prefix(44) == WAVConsumer.header(bytes: total * 2))
        let decoded = Array(wav.dropFirst(44))
        #expect(decoded.count == total * 2)
        func sample(_ bytes: [UInt8], _ frame: Int) -> Double {
            Double(Int16(bitPattern: UInt16(bytes[frame * 2]) | UInt16(bytes[frame * 2 + 1]) << 8))
        }
        let original = Array(source)
        let rmsError = sqrt((0..<total).reduce(0.0) { error, frame in
            let diff = sample(decoded, frame) - sample(original, frame)
            return error + diff * diff
        } / Double(total))
        #expect(rmsError < 1_000)
    }

    @Test(arguments: [14, 180, 500])
    func tenSecondsSurvivePacketBoundaries(payloadBytes: Int) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = try makeStandaloneRecording(in: directory)
        let frames = 160_000
        let pcm = Data((0..<(frames * 2)).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 8)) })
        var offset = 0
        while offset < frames {
            if offset >= 144_000 && recording.metrics.framesAtStop == nil {
                try recording.markStopped(offset: offset)
            }
            let end = min(offset + payloadBytes / 2, frames)
            try recording.append(offset: offset, payload: pcm[(offset * 2)..<(end * 2)])
            offset = end
        }
        try recording.finish(expectedFrames: frames, peakQueueFrames: 16_000, watchElapsedMS: 0)
        let file = try Data(contentsOf: recording.file)
        #expect(file == WAVConsumer.header(bytes: pcm.count) + pcm)
        let json = recording.file.deletingPathExtension().appendingPathExtension("ble.json")
        let metrics = try JSONDecoder().decode(BLEAudioRecording.Metrics.self, from: Data(contentsOf: json))
        #expect(metrics.complete)
        #expect(metrics.frames == frames)
        #expect(metrics.packets == (pcm.count + payloadBytes - 1) / payloadBytes)
        let stop = try #require(metrics.framesAtStop)
        #expect(stop >= 144_000 && stop < frames)
    }

    @Test func preservesPCMOnBothSidesOfStopMarker() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = try makeStandaloneRecording(in: directory)
        let first = Data([1, 2, 3, 4])
        let tail = Data([5, 6])
        try recording.append(offset: 0, payload: first)
        try recording.markStopped(offset: 2)
        try recording.append(offset: 2, payload: tail)
        try recording.finish(expectedFrames: 3, peakQueueFrames: 2, watchElapsedMS: 12)

        #expect(recording.metrics.framesAtStop == 2)
        #expect(recording.metrics.complete)
        #expect(recording.metrics.expectedFrames == 3)
        #expect(recording.metrics.watchPeakQueueFrames == 2)
        let wav = try Data(contentsOf: recording.file)
        #expect(wav == WAVConsumer.header(bytes: 6) + first + tail)
    }

    @Test func rejectsDiscontinuousOffsetsAndShortTail() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = try makeStandaloneRecording(in: directory)
        try recording.append(offset: 0, payload: Data([1, 2]))
        #expect(throws: ProtocolFailure.self) {
            try recording.append(offset: 2, payload: Data([3, 4]))
        }
        #expect(recording.metrics.gapExpectedFrame == 1)
        #expect(recording.metrics.gapReceivedFrame == 2)
        try recording.markStopped(offset: 1)
        #expect(throws: ProtocolFailure.self) {
            try recording.finish(expectedFrames: 3, peakQueueFrames: 2, watchElapsedMS: 12)
        }
        recording.fail("缺帧")
        let evidence = try Data(contentsOf: recording.file.deletingPathExtension().appendingPathExtension("ble.json"))
        let metrics = try JSONDecoder().decode(BLEAudioRecording.Metrics.self, from: evidence)
        #expect(!metrics.complete)
        #expect(metrics.frames == 1)
        #expect(metrics.expectedFrames == 3)
    }
}
