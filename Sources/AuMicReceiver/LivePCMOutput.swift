import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio
import Synchronization
import AuMicCore

struct PlaybackSnapshot: Codable, Equatable, Sendable {
    let sessionID: String
    let deviceUID: String
    var state = "buffering"
    var receivedFrames = 0
    var playedFrames = 0
    var queueHighWaterFrames = 0
    var underrunEpisodes = 0
    var error: String?
}

struct PlaybackProgress: Sendable {
    var snapshot: PlaybackSnapshot
    var started = false
    var inputEnded = false
    var playbackAllowed = true
    var minimumStartFrames = CaptureLimits.sampleRate
    private(set) var tailPending = false
    private var starved = false

    init(snapshot: PlaybackSnapshot) { self.snapshot = snapshot }

    mutating func appended(_ frames: Int) {
        snapshot.receivedFrames += frames
        starved = false
        snapshot.queueHighWaterFrames = max(snapshot.queueHighWaterFrames, snapshot.receivedFrames - snapshot.playedFrames)
    }

    mutating func played(_ frames: Int) -> Bool {
        guard snapshot.state != "failed", snapshot.state != "drained" else { return false }
        snapshot.playedFrames += frames
        guard snapshot.playedFrames == snapshot.receivedFrames else { return false }
        if inputEnded { return finishIfDrained() }
        if !starved { snapshot.underrunEpisodes += 1; starved = true }
        return false
    }

    mutating func finishInput(padTail: Bool = false) -> Bool {
        guard !inputEnded, snapshot.state != "failed" else { return false }
        inputEnded = true
        tailPending = padTail && snapshot.receivedFrames > 0
        snapshot.state = "draining"
        return finishIfDrained()
    }
    mutating func playedTail() -> Bool {
        guard tailPending else { return false }
        tailPending = false
        return finishIfDrained()
    }
    private mutating func finishIfDrained() -> Bool {
        guard inputEnded, !tailPending, snapshot.state == "draining",
              snapshot.playedFrames == snapshot.receivedFrames else { return false }
        snapshot.state = "drained"
        return true
    }
    mutating func beginPlaybackIfReady() -> Bool {
        guard playbackAllowed, !started, snapshot.state != "failed",
              (snapshot.receivedFrames >= minimumStartFrames || inputEnded),
              snapshot.receivedFrames > 0 else { return false }
        started = true
        snapshot.state = inputEnded ? "draining" : "playing"
        return true
    }
}

/// Receiver-queue PCM storage. The player continues to supply real played-back
/// callbacks, including the output device's tail, while the ring bounds staging.
private struct PlaybackRing {
    private var samples = Array(repeating: Float.zero, count: CaptureLimits.queuedFrames)
    private var readIndex = 0
    private var writeIndex = 0
    private(set) var count = 0

    mutating func append(_ chunk: PCMChunk) {
        precondition(chunk.frames <= samples.count - count)
        chunk.data.withUnsafeBytes { bytes in
            for frame in 0..<chunk.frames {
                let sample = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: frame * 2, as: Int16.self))
                samples[writeIndex] = Float(sample) / 32768
                writeIndex += 1
                if writeIndex == samples.count { writeIndex = 0 }
            }
        }
        count += chunk.frames
    }

    mutating func remove(_ frames: Int, into channel: UnsafeMutablePointer<Float>) {
        precondition(frames <= count)
        samples.withUnsafeBufferPointer { buffer in
            let first = min(frames, buffer.count - readIndex)
            channel.update(from: buffer.baseAddress!.advanced(by: readIndex), count: first)
            if first < frames {
                channel.advanced(by: first).update(from: buffer.baseAddress!, count: frames - first)
            }
        }
        readIndex = (readIndex + frames) % samples.count
        count -= frames
    }
}

protocol PlaybackDevice: AnyObject {
    func validate() throws
    func schedule(_ buffer: AVAudioPCMBuffer, played: @escaping @Sendable () -> Void)
    func play()
    func stopPlayback()
}

private final class CoreAudioPlaybackDevice: PlaybackDevice {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let deviceID: AudioDeviceID
    private let uid: String

    init(uid: String, format: AVAudioFormat) throws {
        self.uid = uid
        deviceID = try InputDevices.virtual(uid, scope: kAudioObjectPropertyScopeOutput)
        guard let unit = engine.outputNode.audioUnit else { throw ProtocolFailure(503, "无法创建音频输出") }
        var selected = deviceID
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &selected, UInt32(MemoryLayout.size(ofValue: selected))) == noErr else {
            throw ProtocolFailure(503, "无法选择虚拟音频输出")
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        try validate()
    }
    func validate() throws {
        guard engine.isRunning, (try? InputDevices.resolve(uid)) == deviceID, let unit = engine.outputNode.audioUnit else {
            engine.stop()
            throw ProtocolFailure(503, "虚拟音频输出已失效，请重新开始")
        }
        var actual: AudioDeviceID = 0
        var size = UInt32(MemoryLayout.size(ofValue: actual))
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &actual, &size) == noErr, actual == deviceID else {
            engine.stop()
            throw ProtocolFailure(503, "音频输出设备已改变，已停止输出")
        }
    }
    func schedule(_ buffer: AVAudioPCMBuffer, played: @escaping @Sendable () -> Void) {
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in played() }
    }
    func play() { player.play() }
    func stopPlayback() { player.stop(); engine.stop() }
    deinit { player.stop(); engine.stop() }
}

/// One recording owns its ring, audio graph, and completion counters.
final class LivePCMOutput: PCMConsumer {
    private struct State: Sendable {
        var progress: PlaybackProgress
        var needsRefill = false
    }
    private final class Shared: Sendable {
        let value: Mutex<State>
        init(_ state: State) { value = Mutex(state) }
    }
    private let state: Shared
    private let onProgress: @Sendable () -> Void
    private let device: any PlaybackDevice
    private let format: AVAudioFormat
    private var ring = PlaybackRing()
    private var scheduled = 0
    private var retired = false
    private var padTail = false
    private var tailScheduled = false
    // Device validation alone cannot detect a graph that stopped delivering completions.
    private var drainProgress: (frames: Int, tail: Bool, since: ContinuousClock.Instant)?

    init(sessionID: String, deviceUID: String, device: any PlaybackDevice, format: AVAudioFormat,
         onProgress: @escaping @Sendable () -> Void) {
        self.device = device
        self.format = format
        self.onProgress = onProgress
        state = Shared(State(progress: PlaybackProgress(snapshot: PlaybackSnapshot(sessionID: sessionID, deviceUID: deviceUID))))
    }
    func append(_ chunk: PCMChunk) throws {
        guard !retired else { throw ProtocolFailure(409, "输出输入已结束") }
        try device.validate()
        try state.value.withLock {
            let progress = $0.progress
            guard !progress.inputEnded, progress.snapshot.error == nil else {
                throw ProtocolFailure(409, "输出输入已结束")
            }
            guard chunk.frames <= CaptureLimits.queuedFrames - (progress.snapshot.receivedFrames - progress.snapshot.playedFrames) else {
                throw ProtocolFailure(503, "播放积压超过\(CaptureLimits.queuedAudioSeconds)秒，请重新开始")
            }
            $0.progress.appended(chunk.frames)
        }
        ring.append(chunk)
        try pump()
    }

    private func pump() throws {
        let action = state.value.withLock {
            if ring.count > 0 || ($0.progress.tailPending && !tailScheduled) { $0.needsRefill = true }
            return (start: $0.progress.beginPlaybackIfReady(), canSchedule: $0.progress.started,
                    played: $0.progress.snapshot.playedFrames, tailPending: $0.progress.tailPending)
        }
        guard action.canSchedule, !retired else { return }
        // Schedule at most one second ahead. Excess PCM stays in the ring until
        // the device reports actual playback. Feed small buffers without waiting.
        var available = CaptureLimits.sampleRate - (scheduled - action.played)
        while ring.count > 0, available > 0 {
            let frames = min(ring.count, available, CaptureLimits.sampleRate / 10)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let channel = buffer.floatChannelData?[0] else {
                throw ProtocolFailure(500, "无法分配播放缓冲")
            }
            buffer.frameLength = AVAudioFrameCount(frames)
            ring.remove(frames, into: channel)
            scheduled += frames
            available -= frames
            device.schedule(buffer) { [state, onProgress] in
                let notify = state.value.withLock {
                    guard $0.progress.snapshot.state != "failed", $0.progress.snapshot.state != "drained" else {
                        return false
                    }
                    let drained = $0.progress.played(frames)
                    let refill = $0.needsRefill
                    $0.needsRefill = false
                    return drained || refill
                }
                if notify { onProgress() }
            }
        }
        if action.tailPending, !tailScheduled, ring.count == 0, available >= CaptureLimits.sampleRate / 5 {
            try scheduleTail()
        }
        state.value.withLock { $0.needsRefill = ring.count > 0 || (action.tailPending && !tailScheduled) }
        if action.start { device.play() }
    }

    private func scheduleTail() throws {
        let frames = CaptureLimits.sampleRate / 5
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.floatChannelData?[0] else {
            throw ProtocolFailure(500, "无法分配听写收尾缓冲")
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        channel.update(repeating: 0, count: frames)
        tailScheduled = true
        device.schedule(buffer) { [state, onProgress] in
            if state.value.withLock({ $0.progress.playedTail() }) { onProgress() }
        }
    }

    func configurePlayback(dictation: Bool, shortBuffer: Bool) {
        padTail = dictation
        state.value.withLock {
            $0.progress.playbackAllowed = !dictation
            if shortBuffer { $0.progress.minimumStartFrames = CaptureLimits.sampleRate / 5 }
        }
    }

    func validateDevice() throws { try device.validate() }

    func setPlaybackAllowed(_ allowed: Bool) {
        state.value.withLock { $0.progress.playbackAllowed = allowed }
        if allowed {
            do { try pump() }
            catch { fail(error.localizedDescription) }
        }
    }
    func finish() throws {
        guard !retired else { throw ProtocolFailure(409, "输出输入已结束") }
        try device.validate()
        let drained = state.value.withLock { $0.progress.finishInput(padTail: padTail) }
        try pump()
        if drained { onProgress() }
        else { checkDrainProgress() }
    }
    func cancel() {
        guard !retired else { return }
        fail("录音未完成，实时输出已停止")
    }
    private func fail(_ reason: String) {
        state.value.withLock {
            $0.progress.snapshot.state = "failed"
            $0.progress.snapshot.error = reason
        }
        retire()
    }
    private func retire() {
        guard !retired else { return }
        retired = true
        device.stopPlayback()
    }
    private func checkDrainProgress() {
        let progress = state.value.withLock { $0.progress }
        guard progress.snapshot.state == "draining", progress.playbackAllowed else { return }
        let frames = progress.snapshot.playedFrames
        let tail = progress.tailPending
        guard let last = drainProgress, last.frames == frames, last.tail == tail else {
            drainProgress = (frames, tail, .now)
            return
        }
        // The pump schedules at most a second of audio in 100 ms slices.
        guard last.since.duration(to: .now) >= .seconds(2) else { return }
        let stalled = state.value.withLock { item in
            guard item.progress.snapshot.state == "draining",
                  item.progress.snapshot.playedFrames == frames, item.progress.tailPending == tail else { return false }
            item.progress.snapshot.state = "failed"
            item.progress.snapshot.error = "尾音播放无进展，已停止输出"
            return true
        }
        if stalled { retire() }
    }
    func snapshot() -> PlaybackSnapshot { state.value.withLock { $0.progress.snapshot } }

    // Only the receiver queue services the graph. Reading progress never runs device code.
    func advance() -> PlaybackSnapshot {
        let phase = state.value.withLock { $0.progress.snapshot.state }
        if phase != "drained", phase != "failed" {
            do { try device.validate(); try pump(); checkDrainProgress() }
            catch { fail(error.localizedDescription) }
        }
        let result = state.value.withLock { $0.progress.snapshot }
        if result.state == "drained" { retire() }
        return result
    }
}

/// Active output is the admission gate; the graph stops with that session.
final class LiveOutputs {
    private(set) var deviceUID: String
    func switchDevice(to uid: String) {
        precondition(active == nil)
        deviceUID = uid
    }
    private var active: (id: String, output: LivePCMOutput)?
    private var recent: [PlaybackSnapshot] = []
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(CaptureLimits.sampleRate),
                                       channels: 1, interleaved: false)!
    var onPrepared: (String, Duration) -> Void = { _, _ in }
    var onDrain: @Sendable (String) -> Void = { _ in }
    var activeSessionID: String? { active?.id }
    private let makeDevice: (String, AVAudioFormat) throws -> any PlaybackDevice

    init(deviceUID: String, makeDevice: @escaping (String, AVAudioFormat) throws -> any PlaybackDevice = {
        try CoreAudioPlaybackDevice(uid: $0, format: $1)
    }) {
        self.deviceUID = deviceUID
        self.makeDevice = makeDevice
    }
    func create(id: String) throws -> any PCMConsumer {
        if let active {
            guard active.id == id else { throw ProtocolFailure(409, "上一段尾音尚未播完") }
            return active.output
        }
        guard !recent.contains(where: { $0.sessionID == id }) else { throw ProtocolFailure(409, "播放会话已结束") }
        let started = ContinuousClock.now
        let selected = try makeDevice(deviceUID, format)
        let notify = onDrain
        let output = LivePCMOutput(sessionID: id, deviceUID: deviceUID, device: selected, format: format) { notify(id) }
        active = (id, output)
        onPrepared(id, started.duration(to: .now))
        return output
    }
    func setPlaybackAllowed(_ allowed: Bool, id: String) {
        if let active, active.id == id { active.output.setPlaybackAllowed(allowed) }
    }
    func validateOutput(id: String) throws {
        guard let active, active.id == id else { throw ProtocolFailure(503, "本段的虚拟音频输出未就绪") }
        try active.output.validateDevice()
    }
    func configurePlayback(id: String, dictation: Bool, shortBuffer: Bool) {
        if let active, active.id == id { active.output.configurePlayback(dictation: dictation, shortBuffer: shortBuffer) }
    }
    func cancel(id: String) {
        if let active, active.id == id { active.output.cancel() }
    }
    func advance() {
        guard let active else { return }
        let item = active.output.advance()
        guard item.state == "drained" || item.state == "failed" else { return }
        self.active = nil
        recent.append(item)
        if recent.count > SessionStore.recentSessionLimit { recent.removeFirst() }
    }

    var snapshots: [PlaybackSnapshot] {
        guard let active else { return recent }
        return recent + [active.output.snapshot()]
    }
}
