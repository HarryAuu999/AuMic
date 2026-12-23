import AuMicCore
import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import AuMicReceiver

private final class TestDevice: PlaybackDevice {
    func validate() throws {}
    func schedule(_ buffer: AVAudioPCMBuffer, played: @escaping @Sendable () -> Void) { played() }
    func play() {}
    func stopPlayback() {}
}

private final class RouteFixture {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let queue = DispatchQueue(label: "AuMic.route-test")
    let output = LiveOutputs(deviceUID: MicrophoneRoute.blackHole.output, makeDevice: { _,_ in TestDevice() })
    let server: ReceiverCoordinator
    final class State: Sendable { let value = Mutex(ReceiverSnapshot()) }
    let state = State()
    let setBuiltInAvailable: (Bool) -> Void
    init(initial: String = "original") throws {
        let folder = folder
        final class Device {
            var current = "original"
            var failGold = false
            var builtInAvailable = true
        }
        let device = Device()
        device.current = initial
        setBuiltInAvailable = { device.builtInAvailable = $0 }
        read = { device.current }
        fail = { device.failGold = true }
        disconnect = { device.current = "original"; device.failGold = true }
        func mode(_ uid: String) -> InputMode {
            InputMode(journal: folder.appendingPathComponent("input-recovery.json"), target: uid,
                      current: { device.current }, select: { selected in
                if selected == "offline-headset" { throw InputDevices.Offline() }
                if selected == "BuiltInMicrophoneDevice" && !device.builtInAvailable {
                    throw ProtocolFailure(503, "built-in offline")
                }
                if selected == MicrophoneRoute.gold.input && device.failGold {
                    throw ProtocolFailure(503, "simulated selection failure")
                }
                device.current = selected
            })
        }
        let captured = state
        server = try ReceiverCoordinator(host: "127.0.0.1", port: 18881, token: "test",
            directory: folder.appendingPathComponent("recordings"), managed: true,
            settings: .init(automatic: false), inputMode: mode(MicrophoneRoute.blackHole.input),
            outputs: output, modeFactory: mode, queue: queue) { value in captured.value.withLock { $0 = value } }
    }
    let read: () -> String
    let fail: () -> Void
    let disconnect: () -> Void
    func prepare() { server.prepareManualInput(); queue.sync {} }
    func change(_ route: MicrophoneRoute, available: Bool = true) -> Bool {
        let result = Mutex(false)
        server.switchMicrophone(to: route, validate: { _ in
            if !available { throw ProtocolFailure(503,"missing") }
        }) { success in result.withLock { $0 = success } }
        queue.sync {}
        return result.withLock { $0 }
    }
    deinit { try? FileManager.default.removeItem(at: folder) }
}

@Test func routeRemembersSelectionAndPreservesCustomPair() {
    let custom = MicrophoneRoute(input: "in", output: "out")
    #expect(MicrophoneRoute.initial(configured: custom, saved: nil) == custom)
    #expect(MicrophoneRoute.initial(configured: custom, saved: "GoldMic") == .gold)
    #expect(MicrophoneRoute.initial(configured: custom, saved: "BlackHole") == .blackHole)
    #expect(MicrophoneRoute.choices(configured: .blackHole).count == 2)
}
@Test func idleSwitchDoesNotStealInputAndActiveSwitchRestoresOriginal() throws {
    let fixture = try RouteFixture()
    #expect(fixture.change(.gold))
    #expect(fixture.read() == "original")
    fixture.prepare()
    #expect(fixture.read() == MicrophoneRoute.gold.input)
    #expect(fixture.change(.blackHole))
    #expect(fixture.read() == MicrophoneRoute.blackHole.input)
    #expect(fixture.output.deviceUID == MicrophoneRoute.blackHole.output)
    #expect(fixture.change(.gold))
    #expect(fixture.output.deviceUID == MicrophoneRoute.gold.output)
    fixture.server.exitMode()
    fixture.queue.sync {}
    #expect(fixture.read() == "original")
}
@Test func unavailableRouteAndFailedSelectionPreserveBlackHole() throws {
    let fixture = try RouteFixture()
    fixture.prepare()
    #expect(!fixture.change(.gold, available: false))
    fixture.fail()
    #expect(!fixture.change(.gold))
    #expect(fixture.read() == MicrophoneRoute.blackHole.input)
    #expect(fixture.output.deviceUID == MicrophoneRoute.blackHole.output)
    #expect(fixture.state.value.withLock { $0.prepared && $0.microphone == .blackHole })
}
@Test func activeTransferBlocksSwitchUntilNextSession() throws {
    let fixture = try RouteFixture()
    fixture.prepare()
    let run = try fixture.queue.sync { try fixture.server.beginBLE(lowLatencyRequested: true) }
    #expect(!fixture.change(.gold))
    fixture.queue.sync {
        run.recording.fail("cancelled")
        fixture.server.failedBLE(id: run.id)
    }
    #expect(fixture.change(.gold))
    try fixture.queue.sync {
        let next = try fixture.server.beginBLE(lowLatencyRequested: true)
        try next.recording.append(offset: 0, payload: Data([1,0,2,0]))
        try next.recording.markStopped(offset: 2)
        try next.recording.finish(expectedFrames: 2, peakQueueFrames: 0, watchElapsedMS: 0)
        #expect(fixture.output.snapshots.last?.deviceUID == MicrophoneRoute.gold.output)
    }
}

@Test func disappearingGoldMicDoesNotTrapUserOnIt() throws {
    let fixture = try RouteFixture()
    #expect(fixture.change(.gold))
    fixture.prepare()
    fixture.queue.sync {
        fixture.disconnect()
        fixture.server.audioDevicesChanged(outputOnline: false)
    }
    #expect(fixture.change(.blackHole))
    fixture.prepare()
    #expect(fixture.read() == MicrophoneRoute.blackHole.input)
    #expect(fixture.output.deviceUID == MicrophoneRoute.blackHole.output)
    fixture.server.exitMode()
    fixture.queue.sync {}
    #expect(fixture.read() == "original")
}

private extension RouteFixture {
    func quit(_ session: String? = nil) async -> ReceiverCoordinator.QuitResult {
        await withCheckedContinuation { continuation in
            server.requestQuit(ending: session) { continuation.resume(returning: $0) }
        }
    }
}

@Test func quitRestoresIdleInputAndClosesAdmission() async throws {
    let fixture = try RouteFixture()
    fixture.prepare()
    let result = await fixture.quit()
    #expect(result == .ready)
    #expect(fixture.read() == "original")
    #expect(!FileManager.default.fileExists(atPath: fixture.folder.appendingPathComponent("input-recovery.json").path))
    fixture.prepare()
    #expect(fixture.read() == "original")
}

@Test func quitOnlyInterruptsConfirmedRecording() async throws {
    let f = try RouteFixture()
    f.prepare()
    let run = try f.queue.sync { try f.server.beginBLE(lowLatencyRequested: true) }
    guard case .recording(let id) = await f.quit() else { Issue.record("missing confirmation"); return }
    try f.queue.sync { try run.recording.append(offset: 0, payload: Data([1,0,2,0])) }
    let stale = await f.quit("other")
    #expect(stale == .recording(id))
    let result = await f.quit(id)
    #expect(result == .ready)
    #expect(f.read() == "original")
    #expect(f.state.value.withLock { $0.recordings.contains { $0.session.state == "failed" } })
}

@Test(arguments: [MicrophoneRoute.gold, .blackHole], [MicrophoneRoute.gold, .blackHole])
func closingWatchModeLeavesNeitherVirtualInput(previous: MicrophoneRoute, active: MicrophoneRoute) throws {
    let f = try RouteFixture(initial: previous.input)
    if active == .gold { #expect(f.change(.gold)) }
    f.prepare()
    #expect(f.read() == active.input)
    f.server.exitMode()
    f.queue.sync {}
    #expect(f.read() == "BuiltInMicrophoneDevice")
    #expect(!f.state.value.withLock { $0.pending })
}

@Test func missingBuiltInRetainsRecoveryUntilRetry() throws {
    let f = try RouteFixture(initial: MicrophoneRoute.gold.input)
    #expect(f.change(.gold))
    f.prepare()
    f.setBuiltInAvailable(false)
    f.server.exitMode()
    f.queue.sync {}
    #expect(f.state.value.withLock { $0.needsRecovery })
    f.setBuiltInAvailable(true)
    f.server.exitMode()
    f.queue.sync {}
    #expect(f.read() == "BuiltInMicrophoneDevice")
    #expect(!f.state.value.withLock { $0.pending })
}

@Test func watchRecoveryRespectsManualSelectionAndOldGeneration() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var current = MicrophoneRoute.blackHole.input
    var writes: [String] = []
    let journal = root.appendingPathComponent("input-recovery.json")
    let mode = InputMode(journal: journal, target: MicrophoneRoute.gold.input,
                         current: { current }, select: { writes.append($0); current = $0 })
    try mode.prepare()
    try mode.restoreAfterWatchMode(generation: UUID())
    #expect(mode.pending)
    current = MicrophoneRoute.blackHole.input
    try mode.restoreAfterWatchMode()
    #expect(!mode.pending)
    #expect(writes == [MicrophoneRoute.gold.input])
    try mode.prepare()
    let restarted = InputMode(journal: journal, target: MicrophoneRoute.blackHole.input,
                              current: { current }, select: { current = $0 })
    try restarted.restoreAfterWatchMode()
    #expect(current == "BuiltInMicrophoneDevice")
    #expect(!mode.pending)
}

@Test func microphoneLabelNeverExposesHardwareIdentifier() {
    let device = "00-11-22-33-44-55:input"
    #expect(InputDevices.displayName(device) { _ in "AirPods Pro" } == "AirPods Pro")
    #expect(InputDevices.displayName(device) { $0 } == "外接麦克风")
    #expect(InputDevices.displayName(device) { _ in "00:11:22:33:44:55" } == "外接麦克风")
    #expect(InputDevices.displayName(device) { _ in nil } == "外接麦克风")
    #expect(InputDevices.displayName("BuiltInMicrophoneDevice") == "Mac 内置麦克风")
    #expect(InputDevices.displayName(MicrophoneRoute.gold.input) == "GoldMic")
    #expect(InputDevices.displayName(InputDevices.inputUID) == "BlackHole 2ch")
}

@Test(arguments: [MicrophoneRoute.gold, .blackHole])
func offlineHeadsetFallsBackAndSwitchRemainsUsable(active: MicrophoneRoute) throws {
    let f = try RouteFixture(initial: "offline-headset")
    if active == .gold { #expect(f.change(.gold)) }
    f.prepare()
    f.server.exitMode()
    f.queue.sync {}
    #expect(f.read() == "BuiltInMicrophoneDevice")
    let after = f.state.value.withLock { $0 }
    #expect(!after.watchSwitchOn && !after.pending && !after.dictationSettingsLocked)
    f.prepare()
    #expect(f.read() == active.input)
    f.setBuiltInAvailable(false)
    f.server.exitMode()
    f.queue.sync {}
    let retry = f.state.value.withLock { $0 }
    #expect(retry.watchSwitchOn && retry.canToggleWatch && retry.pending)
    f.setBuiltInAvailable(true)
    f.server.exitMode()
    f.queue.sync {}
    #expect(f.read() == "BuiltInMicrophoneDevice")
    #expect(!f.state.value.withLock { $0.pending })
}

@Test func oldCodexTitleUpdatesWithoutRenamingCustomProfiles() throws {
    var preset = DictationProfile.presets()[0]
    preset.name = "Codex 聊天"
    var custom = preset
    custom.id = "personal"
    let items = DictationProfile.list(try JSONEncoder().encode([preset,custom]))
    #expect(items.map(\.name) == ["Codex 听写", "Codex 聊天"])
}
