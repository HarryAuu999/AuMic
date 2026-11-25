import Foundation
import Testing
@testable import AuMicReceiver
import AuMicCore

struct BLEAudioRecordingTests {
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
        let recording = try BLEAudioRecording(directory: directory)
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
        let recording = try BLEAudioRecording(directory: directory)
        let frames = 160_000
        let pcm = Data((0..<(frames * 2)).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 8)) })
        var offset = 0
        while offset < frames {
            if offset >= 144_000 && recording.metrics.framesAtStop == nil {
                try recording.markStopped(offset: offset)
            }
            let end = min(offset + payloadBytes / 2, frames)
            let packet = BLEAudioWire.packet(.audio, offset, payload: pcm[(offset * 2)..<(end * 2)])
            let decoded = try BLEAudioWire.read(packet)
            try recording.append(offset: decoded.value, payload: decoded.payload)
            offset = end
        }
        try recording.finish(expectedFrames: frames, peakQueueFrames: 16_000, watchElapsedMS: 0)
        let file = try Data(contentsOf: recording.file)
        #expect(file == WAVConsumer.header(bytes: pcm.count) + pcm)
        let json = recording.file.deletingPathExtension().appendingPathExtension("json")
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
        let recording = try BLEAudioRecording(directory: directory)
        let first = Data([1, 2, 3, 4])
        let tail = Data([5, 6])
        let frame = try BLEAudioWire.read(BLEAudioWire.packet(.audio, 0, payload: first))
        try recording.append(offset: frame.value, payload: frame.payload)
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
        let recording = try BLEAudioRecording(directory: directory)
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
        let evidence = try Data(contentsOf: recording.file.deletingPathExtension().appendingPathExtension("json"))
        let metrics = try JSONDecoder().decode(BLEAudioRecording.Metrics.self, from: evidence)
        #expect(!metrics.complete)
        #expect(metrics.frames == 1)
        #expect(metrics.expectedFrames == 3)
    }
}
