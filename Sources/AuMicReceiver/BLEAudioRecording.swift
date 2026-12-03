import AuMicCore
import Foundation
import OSLog

/// One transfer, owned by the receiver's serial queue.
final class BLEAudioRecording {
    struct Metrics: Codable, Sendable {
        var frames = 0
        var packets = 0
        var codec: String?
        var lowLatencyRequested: Bool?
        var payloadBytes = 0
        var expectedFrames: Int?
        var framesAtStop: Int?
        var watchPeakQueueFrames: Int?
        var watchStopToFinishSendMS: Int?
        var macStopMarkerToSavedMS: Int?
        var macStopMarkerToArchiveObservedMS: Int?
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
    private let saveDiagnostics: Bool
    private let metricsQueue: DispatchQueue?
    private static let log = Logger(subsystem: "com.harry.aumic.mac", category: "BLEArchive")
    private let endIncomplete: (String, SessionStore.IncompleteAudio) -> Void
    private let startedAt = ContinuousClock.now
    private var lastPacket: ContinuousClock.Instant?
    private var stopMarker: ContinuousClock.Instant?

    func progressPacket() -> Data { BLEAudioWire.packet(.progress, metrics.frames) }

    init(file: URL, sink: any PCMConsumer, saveDiagnostics: Bool = true, lowLatencyRequested: Bool? = nil,
         metricsQueue: DispatchQueue? = nil,
         endIncomplete: ((String, SessionStore.IncompleteAudio) -> Void)? = nil) {
        self.file = file
        self.sink = sink
        self.saveDiagnostics = saveDiagnostics
        self.metricsQueue = metricsQueue
        metrics.lowLatencyRequested = lowLatencyRequested
        self.endIncomplete = endIncomplete ?? { _, _ in sink.cancel() }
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
        metrics.complete = true
        if metricsQueue == nil {
            metrics.macStopMarkerToSavedMS = BLEAudioWire.milliseconds(stopMarker.duration(to: .now))
            do { try saveMetrics() }
            catch { metrics.complete = false; throw error }
        }
    }

    func observeCompletedArchive() {
        guard metricsQueue != nil, metrics.macStopMarkerToArchiveObservedMS == nil, let stopMarker else { return }
        metrics.macStopMarkerToArchiveObservedMS = BLEAudioWire.milliseconds(stopMarker.duration(to: .now))
        try? saveMetrics()
    }

    func fail(_ error: String, audio: SessionStore.IncompleteAudio = .discard) {
        guard metrics.error == nil else { return }
        metrics.complete = false
        metrics.error = error
        endIncomplete(error, audio)
        try? saveMetrics()
    }

    private func saveMetrics() throws {
        guard saveDiagnostics else { return }
        let target = file.deletingPathExtension().appendingPathExtension("ble.json")
        let metrics = metrics
        if let metricsQueue {
            metricsQueue.async {
                do { try JSONEncoder().encode(metrics).write(to: target, options: .atomic) }
                catch { Self.log.error("Failed to write BLE timing metrics") }
            }
        } else {
            try JSONEncoder().encode(metrics).write(to: target, options: .atomic)
        }
    }
}

// Original packet boundaries flow directly to playback and optional archive.
final class BLESessionSink: PCMConsumer {
    private let store: SessionStore
    private let id: String
    private var onFirstPCM: (() throws -> Void)?

    init(store: SessionStore, id: String, onFirstPCM: (() throws -> Void)? = nil) {
        self.store = store
        self.id = id
        self.onFirstPCM = onFirstPCM
    }

    func append(_ chunk: PCMChunk) throws {
        if let start = onFirstPCM {
            onFirstPCM = nil
            try start()
        }
        try store.appendBluetooth(id: id, chunk: chunk)
    }

    func finish() throws {
        try store.stopBluetooth(id: id)
    }

    func cancel() { store.fail(id: id, reason: "蓝牙收音中断") }

    func endIncomplete(reason: String, audio: SessionStore.IncompleteAudio) {
        store.fail(id: id, reason: reason, audio: audio)
    }
}
