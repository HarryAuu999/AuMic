import AuMicCore
import Foundation

/// One transfer, owned by the peripheral manager's main queue.
final class BLEAudioRecording {
    struct Metrics: Codable {
        var frames = 0
        var packets = 0
        var codec: String?
        var payloadBytes = 0
        var expectedFrames: Int?
        var framesAtStop: Int?
        var watchPeakQueueFrames: Int?
        var watchStopToFinishSendMS: Int?
        var macStopMarkerToSavedMS: Int?
        var firstPacketMS: Int?
        var maxPacketGapMS = 0
        var gapExpectedFrame: Int?
        var gapReceivedFrame: Int?
        var complete = false
        var error: String?
    }

    let file: URL
    private(set) var metrics = Metrics()
    private let sink: any PCMConsumer
    private let startedAt = ContinuousClock.now
    private var lastPacket: ContinuousClock.Instant?
    private var stopMarker: ContinuousClock.Instant?

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = directory.appendingPathComponent("BLE-\(UUID().uuidString).wav")
        sink = try WAVConsumer(url: file)
    }

    init(file: URL, sink: any PCMConsumer) {
        self.file = file
        self.sink = sink
    }

    func append(offset: Int, payload: Data, compressed: Bool = false) throws {
        let codec = compressed ? "ima-adpcm" : "pcm16"
        guard metrics.codec == nil || metrics.codec == codec else {
            throw ProtocolFailure(400, "同一段蓝牙录音的编码发生变化")
        }
        let pcm = try compressed ? BLEADPCM.decode(payload) : payload
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2),
              offset + pcm.count / 2 <= BLEAudioWire.maxFrames else {
            throw ProtocolFailure(400, "蓝牙音频大小无效")
        }
        guard offset == metrics.frames else {
            metrics.gapExpectedFrame = metrics.frames
            metrics.gapReceivedFrame = offset
            throw ProtocolFailure(409, "蓝牙音频有缺口 · 预计帧 \(metrics.frames)，实际 \(offset)")
        }
        let now = ContinuousClock.now
        let chunk = PCMChunk(sequence: metrics.packets, startFrame: offset, data: pcm)
        try sink.append(chunk)
        metrics.codec = codec
        metrics.payloadBytes += payload.count
        metrics.frames += chunk.frames
        metrics.packets += 1
        if let lastPacket {
            metrics.maxPacketGapMS = max(metrics.maxPacketGapMS, BLEAudioWire.milliseconds(lastPacket.duration(to: now)))
        } else {
            metrics.firstPacketMS = BLEAudioWire.milliseconds(startedAt.duration(to: now))
        }
        lastPacket = now
    }

    func markStopped(offset: Int) throws {
        guard stopMarker == nil, offset == metrics.frames else {
            throw ProtocolFailure(409, "蓝牙停录标记与已收帧数不一致")
        }
        stopMarker = .now
        metrics.framesAtStop = metrics.frames
    }

    func finish(expectedFrames: Int, peakQueueFrames: Int, watchElapsedMS: Int) throws {
        metrics.expectedFrames = expectedFrames
        metrics.watchPeakQueueFrames = peakQueueFrames
        metrics.watchStopToFinishSendMS = watchElapsedMS
        guard let stopMarker, expectedFrames > 0, expectedFrames == metrics.frames else {
            throw ProtocolFailure(409, "蓝牙尾音帧数不完整")
        }
        try sink.finish()
        metrics.macStopMarkerToSavedMS = BLEAudioWire.milliseconds(stopMarker.duration(to: .now))
        metrics.complete = true
        do { try saveMetrics() }
        catch { metrics.complete = false; throw error }
    }

    func fail(_ error: String) {
        metrics.complete = false
        metrics.error = error
        sink.cancel()
        try? saveMetrics()
    }

    private func saveMetrics() throws {
        try JSONEncoder().encode(metrics).write(to: file.deletingPathExtension().appendingPathExtension("ble.json"), options: .atomic)
    }
}

// Coalesce small radio packets before writing to the same store and live output as Wi-Fi.
final class BLESessionSink: PCMConsumer {
    private let store: SessionStore
    private let id: String
    private var chunker = PCMChunker(milliseconds: 250)
    private var onFirstPCM: (() throws -> Void)?

    init(store: SessionStore, id: String, onFirstPCM: (() throws -> Void)? = nil) {
        self.store = store
        self.id = id
        self.onFirstPCM = onFirstPCM
    }

    private func write(_ chunks: [PCMChunk]) throws {
        for chunk in chunks {
            _ = try store.append(id: id, sequence: chunk.sequence, start: chunk.startFrame,
                                 frames: chunk.frames, body: chunk.data)
        }
    }

    func append(_ chunk: PCMChunk) throws {
        if let start = onFirstPCM {
            onFirstPCM = nil
            try start()
        }
        try write(chunker.append(chunk.data))
    }

    func finish() throws {
        try write(chunker.append(Data(), final: true))
        _ = try store.stop(id: id, request: StopRequest(finalSequence: chunker.finalSequence,
                                                         totalFrames: chunker.totalFrames))
    }

    func cancel() { store.fail(id: id, reason: "蓝牙收音中断") }
}
