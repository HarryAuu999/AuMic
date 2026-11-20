import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio
import Synchronization
import AuMicCore

struct PlaybackSnapshot: Codable, Sendable {
    let sessionID: String
    let deviceUID: String
    var state = "buffering"
    var receivedFrames = 0
    var playedFrames = 0
    var queueHighWaterFrames = 0
    var underrunEpisodes = 0
    var error: String?
}

/// Methods are confined to HTTPServer's serial queue. AVAudioPlayerNode renders
/// continuously; callbacks capture only a Sendable Mutex, never this controller.
final class LivePCMOutput: PCMConsumer {
    private struct Progress: Sendable {
        var snapshot: PlaybackSnapshot
        var started = false
        var inputEnded = false
        var starved = false
    }
    private final class Shared: Sendable {
        let value: Mutex<Progress>
        init(_ initial: Progress) { value = Mutex(initial) }
    }
    private let progress: Shared
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private let deviceID: AudioDeviceID
    private let uid: String
    private var stopped = false

    init(sessionID: String, deviceUID: String) throws {
        uid = deviceUID
        progress = Shared(Progress(snapshot: PlaybackSnapshot(sessionID: sessionID, deviceUID: deviceUID)))
        deviceID = try Self.resolve(deviceUID)
        guard let unit = engine.outputNode.audioUnit else { throw ProtocolFailure(503, "无法创建音频输出") }
        var selected = deviceID
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &selected, UInt32(MemoryLayout.size(ofValue: selected))) == noErr else {
            throw ProtocolFailure(503, "无法选择BlackHole输出，未回落到扬声器")
        }
        engine.attach(player)
        // One persistent node and mixer preserve sample continuity across buffers;
        // the engine resamples 16kHz mono to the selected device's actual format.
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare(); try engine.start()
        try validateDevice()
    }
    private static func resolve(_ uid: String) throws -> AudioDeviceID {
        guard uid == InputDevices.sendUID else { throw ProtocolFailure(400, "未知实时输出设备") }
        return try InputDevices.resolve(uid)
    }
    private func validateDevice() throws {
        guard !stopped, engine.isRunning, try Self.resolve(uid) == deviceID, let unit = engine.outputNode.audioUnit else { throw ProtocolFailure(503, "BlackHole输出已失效，请重新开始") }
        var actual: AudioDeviceID = 0; var size = UInt32(MemoryLayout.size(ofValue: actual))
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &actual, &size) == noErr, actual == deviceID else { throw ProtocolFailure(503, "音频输出设备已改变，已停止输出") }
    }
    func append(_ chunk: PCMChunk) throws {
        try validateDevice()
        try progress.value.withLock {
            guard !$0.inputEnded, $0.snapshot.error == nil else { throw ProtocolFailure(409, "输出输入已结束") }
            guard $0.snapshot.receivedFrames - $0.snapshot.playedFrames + chunk.frames <= 48000 else { throw ProtocolFailure(503, "播放积压超过3秒，请重新开始") }
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk.frames)), let channel = buffer.floatChannelData?[0] else { throw ProtocolFailure(500, "无法分配播放缓冲") }
        buffer.frameLength = AVAudioFrameCount(chunk.frames)
        chunk.data.withUnsafeBytes { bytes in
            for i in 0..<chunk.frames { channel[i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 }
        }
        progress.value.withLock {
            $0.snapshot.receivedFrames += chunk.frames; $0.starved = false
            $0.snapshot.queueHighWaterFrames = max($0.snapshot.queueHighWaterFrames, $0.snapshot.receivedFrames - $0.snapshot.playedFrames)
        }
        let shared = progress; let frames = chunk.frames
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            shared.value.withLock {
                guard $0.snapshot.state != "failed" else { return }
                $0.snapshot.playedFrames += frames
                if $0.snapshot.playedFrames == $0.snapshot.receivedFrames {
                    if $0.inputEnded { $0.snapshot.state = "drained" }
                    else if !$0.starved { $0.snapshot.underrunEpisodes += 1; $0.starved = true }
                }
            }
        }
        startIfReady()
    }
    private func startIfReady() {
        let shouldStart = progress.value.withLock {
            guard !$0.started, ($0.snapshot.receivedFrames >= 16000 || $0.inputEnded), $0.snapshot.receivedFrames > 0 else { return false }
            $0.started = true; $0.snapshot.state = $0.inputEnded ? "draining" : "playing"; return true
        }
        if shouldStart { player.play() }
    }
    func finish() throws {
        try validateDevice()
        progress.value.withLock {
            $0.inputEnded = true
            $0.snapshot.state = $0.snapshot.playedFrames == $0.snapshot.receivedFrames ? "drained" : "draining"
        }
        startIfReady()
    }
    func cancel() {
        if progress.value.withLock({ $0.snapshot.state != "failed" }) { fail("录音未完成，实时输出已停止") }
    }
    private func fail(_ reason: String) {
        progress.value.withLock { $0.snapshot.state = "failed"; $0.snapshot.error = reason }
        if !stopped { stopped = true; player.stop(); engine.stop() }
    }
    func snapshot() -> PlaybackSnapshot {
        let current = progress.value.withLock { $0.snapshot }
        if current.state == "drained" {
            if !stopped { stopped = true; player.stop(); engine.stop() }
        } else if current.state != "failed" {
            do { try validateDevice() } catch { fail(error.localizedDescription) }
        }
        return progress.value.withLock { $0.snapshot }
    }
    deinit { player.stop(); engine.stop() }
}

/// Like SessionStore, this collection belongs only to HTTPServer's serial queue.
final class LiveOutputs {
    let deviceUID: String
    private var outputs: [String: LivePCMOutput] = [:]
    private var lease = OutputSessionLease()
    init(deviceUID: String) { self.deviceUID = deviceUID }
    func create(id: String) throws -> any PCMConsumer {
        if let existing = outputs[id] { return existing }
        _ = snapshots // retire terminal playback before reserving the next engine
        try lease.reserve(id: id)
        do {
            let output = try LivePCMOutput(sessionID: id, deviceUID: deviceUID)
            outputs[id] = output; return output
        } catch {
            lease.observe(id: id, state: .failed); throw error
        }
    }
    var snapshots: [PlaybackSnapshot] {
        let items = outputs.values.map { $0.snapshot() }
        for item in items {
            if let state = OutputSessionLease.PlaybackState(rawValue: item.state) { lease.observe(id: item.sessionID, state: state) }
        }
        return items
    }
}
