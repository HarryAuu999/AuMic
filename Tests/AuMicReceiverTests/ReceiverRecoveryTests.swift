import Foundation
import AVFoundation
import Testing
import AuMicCore
@testable import AuMicReceiver

private final class PlaybackStub: PlaybackDevice {
    var valid = true
    var samples: [Float] = []
    var completions: [@Sendable () -> Void] = []
    var stops = 0
    func validate() throws {
        if !valid { throw ProtocolFailure(503, "模拟输出设备不可用") }
    }
    func schedule(_ buffer: AVAudioPCMBuffer, played: @escaping @Sendable () -> Void) {
        samples.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        completions.append(played)
    }
    func play() {}
    func stopPlayback() { stops += 1; completions.removeAll() }
}

@Test func dictationPadsTheTailWithoutChangingTheWatchFrameCount() throws {
    let device = PlaybackStub()
    let outputs = LiveOutputs(deviceUID: "fixture") { _, _ in device }
    let output = try outputs.create(id: "voice")
    outputs.configurePlayback(id: "voice", dictation: true, shortBuffer: true)
    let pcm = Data([0, 32, 0, 16])
    try output.append(PCMChunk(sequence: 0, startFrame: 0, data: pcm))
    try output.finish()
    #expect(device.samples.isEmpty)
    outputs.setPlaybackAllowed(true, id: "voice")
    #expect(device.samples == [0.25, 0.125] + Array(repeating: 0, count: 3200))
    #expect(device.completions.count == 2)
    device.completions.removeFirst()()
    #expect(outputs.snapshots.last?.state == "draining")
    device.completions.removeFirst()()
    #expect(outputs.snapshots.last?.state == "drained")
    #expect(outputs.snapshots.last?.playedFrames == 2)
    #expect(outputs.snapshots.last?.receivedFrames == 2)
}

@Test func smallerBufferCanStartOnlyAfterReaderConfirmation() throws {
    let device = PlaybackStub()
    let outputs = LiveOutputs(deviceUID: "fixture") { _, _ in device }
    let output = try outputs.create(id: "voice")
    outputs.configurePlayback(id: "voice", dictation: true, shortBuffer: true)
    try output.append(PCMChunk(sequence: 0, startFrame: 0, data: Data(repeating: 1, count: 6400)))
    #expect(device.samples.isEmpty)
    outputs.setPlaybackAllowed(true, id: "voice")
    #expect(device.samples.count == 3200)
    #expect(outputs.snapshots.last?.state == "playing")
}

@Test(arguments: [false, true]) func packetStallCanExhaustA200MillisecondStartupBuffer(shortBuffer: Bool) throws {
    let device = PlaybackStub()
    let outputs = LiveOutputs(deviceUID: "fixture") { _, _ in device }
    let output = try outputs.create(id: "voice")
    outputs.configurePlayback(id: "voice", dictation: true, shortBuffer: shortBuffer)
    try output.append(PCMChunk(sequence: 0, startFrame: 0, data: Data(repeating: 1, count: 6400)))
    #expect(device.completions.isEmpty)
    outputs.setPlaybackAllowed(true, id: "voice")

    // A stall long enough for the device to consume the available 200 ms of audio.
    for played in device.completions { played() }
    device.completions.removeAll()
    let afterStall = try #require(outputs.snapshots.last)
    #expect(afterStall.playedFrames == (shortBuffer ? 3200 : 0))
    #expect(afterStall.underrunEpisodes == (shortBuffer ? 1 : 0))
}

@Test(arguments: [false, true]) func continuousInputUsesSelectedBufferWithoutDictation(short: Bool) throws {
    let device = PlaybackStub()
    let outputs = LiveOutputs(deviceUID: "fixture") { _, _ in device }
    let output = try outputs.create(id: "voice")
    outputs.configurePlayback(id: "voice", dictation: false, shortBuffer: short)
    try output.append(PCMChunk(sequence: 0, startFrame: 0, data: Data(repeating: 1, count: 6400)))
    for played in device.completions { played() }
    #expect(outputs.snapshots.last?.playedFrames == (short ? 3200 : 0))
}

@Test func eachPlaybackDeviceStopsAfterDrainAndHistoryStaysBounded() throws {
    weak var lastDevice: PlaybackStub?
    var deviceCreations = 0
    let outputs = LiveOutputs(deviceUID: "fixture") { _, _ in
        deviceCreations += 1
        let device = PlaybackStub()
        lastDevice = device
        return device
    }
    for index in 0...SessionStore.recentSessionLimit {
        let id = String(index)
        let active = try outputs.create(id: id)
        let device = try #require(lastDevice)
        try active.append(PCMChunk(sequence: 0, startFrame: 0, data: Data([1, 0])))
        try active.finish()
        #expect(outputs.snapshots.last?.state == "draining")
        #expect(throws: ProtocolFailure.self) { try outputs.create(id: "other") }
        device.completions.removeFirst()()
        #expect(outputs.snapshots.last?.state == "drained")
        #expect(device.stops == 0)
        #expect(outputs.activeSessionID == id)
        outputs.advance()
        #expect(device.stops == 1)
    }
    #expect(deviceCreations == SessionStore.recentSessionLimit + 1)
    #expect(outputs.snapshots.count == SessionStore.recentSessionLimit)
    #expect(outputs.snapshots.first?.sessionID == "1")
}

@Test func oldPlaybackCallbackCannotEndNewSessionAndBrokenDeviceIsRecreated() throws {
    var devices: [PlaybackStub] = []
    let outputs = LiveOutputs(deviceUID: "fixture") { _, _ in
        let device = PlaybackStub()
        devices.append(device)
        return device
    }
    let old = try outputs.create(id: "old")
    let chunk = PCMChunk(sequence: 0, startFrame: 0, data: Data([3, 0]))
    try old.append(chunk)
    try old.finish()
    let delayed = devices[0].completions.removeFirst()
    old.cancel()
    outputs.advance()
    let next = try outputs.create(id: "next")
    try next.append(chunk)
    try next.finish()
    delayed()
    #expect(outputs.snapshots.last?.state == "draining")
    #expect(outputs.snapshots.last?.playedFrames == 0)
    #expect(devices.count == 2)
    devices[1].valid = false
    #expect(outputs.snapshots.last?.state == "draining")
    outputs.advance()
    #expect(outputs.snapshots.last?.state == "failed")
    _ = try outputs.create(id: "after-device-change")
    #expect(devices.count == 3)
    #expect(outputs.snapshots.last?.sessionID == "after-device-change")
}

@Test func playbackRingWrapsWithoutDroppingFramesOrAddingLatencyGate() throws {
    let device = PlaybackStub()
    let outputs = LiveOutputs(deviceUID: "fixture") { _, _ in device }
    let output = try outputs.create(id: "wrap")
    let sampleCount = 64_000
    let samples: [Int16] = (0..<sampleCount).map { Int16(truncatingIfNeeded: $0) }
    let pcm = samples.withUnsafeBytes { Data($0) }
    for offset in stride(from: 0, to: sampleCount, by: 4_000) {
        let bytes = pcm[(offset * 2)..<((offset + 4_000) * 2)]
        try output.append(PCMChunk(sequence: offset / 4_000, startFrame: offset, data: bytes))
        if offset >= 16_000, !device.completions.isEmpty {
            device.completions.removeFirst()()
            let scheduled = device.samples.count
            _ = outputs.snapshots
            #expect(device.samples.count == scheduled)
            outputs.advance()
        }
    }
    try output.finish()
    while !device.completions.isEmpty {
        device.completions.removeFirst()()
        outputs.advance()
    }
    #expect(outputs.snapshots.last?.state == "drained")
    #expect(device.samples == samples.map { Float($0) / 32768 })
}

@Test func playbackCompletionSignalsOneStopOnlyAfterFinalFrame() throws {
    var progress = PlaybackProgress(snapshot: PlaybackSnapshot(sessionID: "A", deviceUID: "fixture"))
    var stops = 0
    let link = DictationLink(start: {}, stop: { stops += 1 })
    try link.arm()
    try link.start(id: "A")
    progress.appended(1600)
    let firstBufferDrained = progress.played(800)
    let endedBeforeFinalBuffer = progress.finishInput()
    #expect(!firstBufferDrained && !endedBeforeFinalBuffer)
    link.uploaded(id: "A")
    #expect(stops == 0)
    if progress.played(800) { link.drained(id: "A") }
    #expect(stops == 1 && link.state == .ended)
    let extraCallback = progress.played(800)
    let extraFinish = progress.finishInput()
    #expect(!extraCallback && !extraFinish)
}

@Test func playbackThatCaughtUpWaitsForInputEndAndIgnoresFailureCallbacks() {
    var progress = PlaybackProgress(snapshot: PlaybackSnapshot(sessionID: "A", deviceUID: "fixture"))
    progress.appended(800)
    let beforeEnd = progress.played(800)
    let atEnd = progress.finishInput()
    let repeatedEnd = progress.finishInput()
    #expect(!beforeEnd && atEnd && !repeatedEnd)
    var failed = PlaybackProgress(snapshot: PlaybackSnapshot(sessionID: "B", deviceUID: "fixture", state: "failed"))
    let failedCallback = failed.played(800)
    let failedFinish = failed.finishInput()
    #expect(!failedCallback && !failedFinish)
}

@Test func shortRecordingCannotPlayUntilStartShortcutReturns() {
    var progress = PlaybackProgress(snapshot: PlaybackSnapshot(sessionID: "held", deviceUID: "fixture"))
    progress.playbackAllowed = false
    progress.appended(800)
    _ = progress.finishInput()
    let held = progress.beginPlaybackIfReady()
    #expect(!held)
    progress.playbackAllowed = true
    let ready = progress.beginPlaybackIfReady()
    let repeated = progress.beginPlaybackIfReady()
    #expect(ready && !repeated)
    #expect(progress.snapshot.state == "draining")
}

@MainActor
struct ReceiverRecoveryTests {
    @Test(arguments: [nil, 24] as [Int32?])
    func unavailableOrChangedDictationTargetDoesNotSendStop(startedTarget: Int32?) throws {
        var toggles = 0
        let link = DictationLink(start: { toggles += 1 }, stop: {
            try DictationShortcut.checkTarget(phase: .stop, frontmost: 42, startedTarget: startedTarget)
            toggles += 1
        })
        try link.arm()
        try link.start(id: "recording")
        link.uploaded(id: "recording")
        link.drained(id: "recording")
        link.drained(id: "recording")
        #expect(link.state == .uncertain)
        #expect(toggles == 1)
        #expect(throws: ProtocolFailure.self) { try link.start(id: "next") }
        try DictationShortcut.checkTarget(phase: .stop, frontmost: 42, startedTarget: 42)
    }

    @Test(arguments: [true, false])
    func startupRestoresOrPreservesManualInputEvenWhenReceiverFails(badConfig: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let local = root.appendingPathComponent(".local")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = badConfig ? "{" : #"{"host":"127.0.0.1","port":18766,"token":"fixture"}"#
        try Data(config.utf8).write(to: local.appendingPathComponent("config.json"))
        // Force the real SessionStore initializer to fail even when the config decodes.
        try Data().write(to: local.appendingPathComponent("recordings"))
        try JSONEncoder().encode("original").write(to: ReceiverModel.recoveryJournal(in: local))
        var input = badConfig ? InputDevices.inputUID : "user-headset"
        var selected: [String] = []
        let model = ReceiverModel(dataDirectory: local, current: { input }, select: { uid in selected.append(uid); input = uid })
        #expect(model.snapshot.message.contains("启动失败"))
        #expect(input == (badConfig ? "original" : "user-headset"))
        #expect(selected == (badConfig ? ["original"] : []))
        #expect(!model.snapshot.pending)
        #expect(ReceiverModel.canQuit(in: local))
    }

    @Test func startupRecoveryFailureCanBeRetriedWithNoReceiver() throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        try JSONEncoder().encode("original").write(to: ReceiverModel.recoveryJournal(in: local))
        var input = InputDevices.inputUID
        var offline = true
        let model = ReceiverModel(dataDirectory: local, current: { input }, select: { uid in
            if offline { throw ProtocolFailure(503, "offline") }
            input = uid
        })
        #expect(model.snapshot.pending)
        #expect(model.snapshot.route.contains("恢复输入失败"))
        #expect(!ReceiverModel.canQuit(in: local))
        model.exitMode()
        #expect(model.snapshot.pending)
        offline = false
        model.exitMode()
        #expect(input == "original")
        #expect(!model.snapshot.pending)
        #expect(model.snapshot.route == "已停用手表麦克风")
        #expect(ReceiverModel.canQuit(in: local))
    }

    @Test func retainedReceiverMessageStaysConsistentAfterExit() throws {
        let link = DictationLink(toggle: {})
        try link.arm()
        let displayed = ReceiverCoordinator.receiverEvent("接收端在线", managed: true, link: link)
        #expect(displayed == "接收端在线")
        #expect(ReceiverCoordinator.receiverEvent(nil, managed: true, link: link).isEmpty)
        let exited = DictationLink(toggle: {})
        #expect(ReceiverCoordinator.receiverEvent(nil, managed: true, link: exited).isEmpty)
        // The view retains the last non-empty receiver event across both mode changes.
        #expect(!displayed.contains(link.detail))
    }
}
