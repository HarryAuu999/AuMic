import AVFoundation
import Foundation
import Synchronization
import Testing
import AuMicCore
@testable import AuMicReceiver

private final class ControlledPlayback: PlaybackDevice, Sendable {
    private let buffers = Mutex<[@Sendable () -> Void]>([])
    let available = Mutex(true)

    func validate() throws {
        guard available.withLock({ $0 }) else { throw ProtocolFailure(503, "fixture: output route changed") }
    }
    func schedule(_ buffer: AVAudioPCMBuffer, played: @escaping @Sendable () -> Void) {
        buffers.withLock { $0.append(played) }
    }
    func play() {}
    func stopPlayback() { buffers.withLock { $0.removeAll() } }
    var callbacks: [@Sendable () -> Void] { buffers.withLock { $0 } }
    var scheduled: Int { buffers.withLock { $0.count } }
    func playTail() {
        let ready = buffers.withLock { queued in
            let ready = queued
            queued.removeAll()
            return ready
        }
        for played in ready { played() }
    }
}

private final class RecordingFixture {
    struct Device {
        var input = "original"
        var signals: [String] = []
        var isReading = false
        var confirmsStart = true
        var observationAvailable = true
        var confirmsStop = true
        var canRestore = true
        var selectionDelayMS: Int? = 0
        var restoreDelayMS: Int? = 0
        var selection: (uid: String, effective: ContinuousClock.Instant)?
        mutating func readInput() -> String {
            if let selection, ContinuousClock.now >= selection.effective {
                input = selection.uid
                self.selection = nil
            }
            return input
        }
        var canStart = true
        var canOpenOutput = true
    }

    final class State: Sendable {
        let device = Mutex(Device())
        let snapshot = Mutex(ReceiverSnapshot())
    }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let queue = DispatchQueue(label: "AuMic.test.requests")
    let state = State()
    let playback = ControlledPlayback()
    let server: ReceiverCoordinator

    init(watchAppReady: @escaping @Sendable (ReceiverDictationSettings) -> Bool = { _ in true },
         requireInputBeforeOutput: Bool = false, switchInputPerRecording: Bool = true, saveDiagnostics: Bool = false,
         automatic: Bool = true, hold: Bool = false, observeUI: Bool = true, key: Data? = nil, playbackBufferArguments: [String] = []) throws {
        let state = state
        let target = InputDevices.inputUID
        let client = DictationAudioClient(object: 41, pid: 42)
        let playback = playback
        let mode = InputMode(journal: directory.appendingPathComponent("input-recovery.json"), target: target,
                             current: { state.device.withLock { $0.readInput() } }, select: { uid in
            try state.device.withLock {
                if uid == "original", !$0.canRestore { throw ProtocolFailure(503, "fixture offline") }
                let delay = uid == "original" ? $0.restoreDelayMS : $0.selectionDelayMS
                // Model device time independently of worker availability during parallel tests.
                $0.selection = delay.map { (uid, ContinuousClock.now.advanced(by: .milliseconds($0))) }
                if delay == 0 { _ = $0.readInput() }
                $0.signals.append(uid)
            }
        })
        let endpoint = DictationEndpoint(trusted: { true }, activate: {}, start: { _ in
            try state.device.withLock {
                guard $0.canStart, $0.input == target else { throw ProtocolFailure(409, "fixture start blocked") }
                $0.signals.append("start")
                $0.isReading = $0.confirmsStart
            }
            return 43
        }, stop: { _, _ in
            state.device.withLock {
                $0.signals.append("stop")
                if $0.confirmsStop { $0.isReading = false }
            }
        }, observe: {
            try state.device.withLock {
                if !$0.observationAvailable, $0.signals.contains("start") {
                    throw ProtocolFailure(503, "fixture observation unavailable")
                }
                let readers: Set<DictationAudioClient> = $0.isReading ? [client] : []
                return DictationAudioSnapshot(readers: readers, watchReaders: readers)
            }
        })
        let outputs = LiveOutputs(deviceUID: target) { _, _ in
            try state.device.withLock {
                guard !requireInputBeforeOutput || $0.input == target else {
                    throw ProtocolFailure(503, "fixture: output reopened on the previous route")
                }
                guard $0.canOpenOutput else { throw ProtocolFailure(503, "fixture: output unavailable") }
            }
            return playback
        }
        if let key {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try key.write(to: directory.appendingPathComponent("return.key"))
        }
        server = try ReceiverCoordinator(host: "127.0.0.1", port: 18766, token: "fixture",
                                directory: directory.appendingPathComponent("recordings"), managed: true,
                                saveDiagnostics: saveDiagnostics, switchInputPerRecording: switchInputPerRecording,
                                settings: ReceiverDictationSettings(automatic: automatic, target: hold ? .custom(DictationProfile.presets()[1]) : .codex), endpoint: endpoint,
                                inputMode: mode, outputs: outputs, watchAppReady: watchAppReady, postReturn: {
                                    state.device.withLock { $0.signals.append("return") }
                                    return true
                                }, playbackBufferArguments: playbackBufferArguments,
                                queue: queue) { update in
            if observeUI { state.snapshot.withLock { $0 = update } }
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    var pending: Bool { state.snapshot.withLock { $0.pending } }
    var link: DictationLink.State { state.snapshot.withLock { $0.linkState } }
    var signals: [String] { state.device.withLock { $0.signals } }

    func request(_ path: String, method: String = "POST", body: Data, headers: [String: String] = [:]) throws -> Data {
        var request = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer fixture\r\nContent-Length: \(body.count)\r\n"
        for (key, value) in headers { request += "\(key): \(value)\r\n" }
        let bytes = Data((request + "\r\n").utf8) + body
        var parser = HTTPRequestParser()
        let result = try parser.append(bytes)
        let parsed = try #require(result)
        return try queue.sync { try server.route(parsed) }
    }

    func create(key: String = UUID().uuidString) throws -> String {
        let response = try request("/v1/sessions", body: JSONEncoder().encode(AudioSpec()),
                                   headers: ["Idempotency-Key": key])
        return try JSONDecoder().decode(SessionCreated.self, from: response).sessionID
    }

    func sendAudio(id: String) throws {
        _ = try request("/v1/sessions/\(id)/chunks/0", body: Data([1, 0, 2, 0]),
                        headers: ["X-Start-Frame": "0", "X-Frame-Count": "2"])
    }

    func stop(id: String) throws -> Bool {
        let response = try request("/v1/sessions/\(id)/stop",
                                   body: JSONEncoder().encode(StopRequest(finalSequence: 0, totalFrames: 2)),
                                   headers: ["X-Wait-For-Playback": "1"])
        return try JSONDecoder().decode(Acknowledgement.self, from: response).complete
    }

    func waitFor(_ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        repeat {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        throw ProtocolFailure(504, "fixture did not reach expected state")
    }
}

@Test(arguments: [false, true], [false, true])
func bluetoothShortBufferDefaultLeavesWiFiUnchanged(bluetooth: Bool, rollback: Bool) throws {
    let fixture = try RecordingFixture(switchInputPerRecording: false, automatic: false,
                                       playbackBufferArguments: rollback ? ["--ble-standard-buffer"] : [])
    fixture.server.prepareManualInput()
    fixture.queue.sync {}
    let pcm = Data(repeating: 1, count: 6400)

    if bluetooth {
        try fixture.queue.sync {
            let run = try fixture.server.beginBLE(lowLatencyRequested: false)
            try run.recording.append(offset: 0, payload: pcm)
        }
    } else {
        let id = try fixture.create()
        _ = try fixture.request("/v1/sessions/\(id)/chunks/0", body: pcm,
                                headers: ["X-Start-Frame": "0", "X-Frame-Count": "3200"])
    }

    #expect((fixture.playback.scheduled > 0) == (bluetooth && !rollback))
    #expect(fixture.signals == [InputDevices.inputUID])
}

@Test func switchingCodexControlBetweenRecordingsKeepsWatchInputUntilExit() async throws {
    let fixture = try RecordingFixture(switchInputPerRecording: false)
    fixture.server.prepareManualInput()
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { $0.prepared && !$0.dictationSettingsLocked })

    let auto = try fixture.create()
    try fixture.sendAudio(id: auto)
    try await fixture.waitFor { fixture.link == .requested }
    #expect(try !fixture.stop(id: auto))
    fixture.server.configureDictation(ReceiverDictationSettings(automatic: false))
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { $0.automatic && $0.dictationSettingsLocked })
    fixture.playback.playTail()
    try await fixture.waitFor { try fixture.stop(id: auto) }
    #expect(fixture.state.snapshot.withLock { !$0.automatic && $0.prepared && !$0.dictationSettingsLocked })

    let manual = try fixture.create()
    try fixture.sendAudio(id: manual)
    #expect(try !fixture.stop(id: manual))
    fixture.playback.playTail()
    try await fixture.waitFor { try fixture.stop(id: manual) }
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop"])

    fixture.server.configureDictation(ReceiverDictationSettings(automatic: true))
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { $0.automatic && $0.prepared })
    let next = try fixture.create()
    try fixture.sendAudio(id: next)
    try await fixture.waitFor { fixture.link == .requested }
    #expect(try !fixture.stop(id: next))
    fixture.playback.playTail()
    try await fixture.waitFor { try fixture.stop(id: next) }
    fixture.server.exitMode()
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { !$0.prepared && !$0.pending })
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop", "start", "stop", "original"])
}

@Test(arguments: [false, true]) func manuallyEnteringModeSwitchesOnceAndKeepsWatchDictationForBothTransports(saveDiagnostics: Bool) async throws {
    let fixture = try RecordingFixture(requireInputBeforeOutput: true, switchInputPerRecording: false, saveDiagnostics: saveDiagnostics)
    if saveDiagnostics { fixture.queue.sync { fixture.server.startSessionClock() } }
    #expect(throws: ProtocolFailure.self) { try fixture.create() }
    #expect(throws: ProtocolFailure.self) { try fixture.queue.sync { try fixture.server.beginBLE(lowLatencyRequested: true) } }
    fixture.server.prepareManualInput()
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { $0.prepared && !$0.needsRecovery })
    #expect(fixture.signals == [InputDevices.inputUID])

    let wifi = try fixture.create()
    try fixture.sendAudio(id: wifi)
    try await fixture.waitFor { fixture.link == .requested }
    fixture.server.exitMode()
    fixture.queue.sync {}
    #expect(fixture.signals == [InputDevices.inputUID, "start"])
    #expect(try !fixture.stop(id: wifi))
    fixture.playback.playTail()
    try await fixture.waitFor { try fixture.stop(id: wifi) }

    try fixture.queue.sync {
        let bluetooth = try fixture.server.beginBLE(lowLatencyRequested: true)
        var encoder = BLEADPCM.Encoder()
        let audio = try encoder.encode(Data([1, 0, 2, 0]))
        try bluetooth.recording.append(offset: 0, payload: audio, compressed: true)
        try bluetooth.recording.markStopped(offset: 2)
        try bluetooth.recording.finish(expectedFrames: 2, peakQueueFrames: 2, watchElapsedMS: 10)
        fixture.server.uploadedBLE(id: bluetooth.id)
    }
    try await fixture.waitFor { fixture.link == .draining }
    fixture.playback.playTail()
    try await fixture.waitFor {
        return fixture.link == .ended && fixture.state.snapshot.withLock { snapshot in
            snapshot.recordings.count == 2 && snapshot.recordings.allSatisfy { $0.session.state == "complete" }
        }
    }
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop", "start", "stop"])
    #expect(fixture.pending)

    fixture.server.exitMode()
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { !$0.prepared && !$0.pending })
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop", "start", "stop", "original"])
    #expect(throws: ProtocolFailure.self) { try fixture.create() }
}

@Test func manualModeRestoreFailureCanBeRetriedWithoutOverwritingUserSelection() throws {
    let fixture = try RecordingFixture(switchInputPerRecording: false)
    fixture.server.prepareManualInput()
    fixture.queue.sync {}
    fixture.state.device.withLock { $0.canRestore = false }
    fixture.server.exitMode()
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { !$0.prepared && $0.needsRecovery })
    #expect(throws: ProtocolFailure.self) { try fixture.create() }
    fixture.state.device.withLock { $0.input = "headset" }
    fixture.server.exitMode()
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { !$0.prepared && !$0.pending })
    #expect(fixture.state.device.withLock { $0.input } == "headset")
}

@Test func closingWatchModeWaitsForTheSystemToApplyOriginalInput() throws {
    let fixture = try RecordingFixture(switchInputPerRecording: false)
    fixture.server.prepareManualInput()
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { $0.prepared && $0.inputUID == InputDevices.inputUID })

    fixture.state.device.withLock { $0.restoreDelayMS = 90 }
    fixture.server.exitMode()
    fixture.queue.sync {}

    #expect(fixture.state.snapshot.withLock { !$0.prepared && !$0.pending && !$0.needsRecovery && $0.inputUID == "original" })
    #expect(fixture.signals == [InputDevices.inputUID, "original"])
}

@Test func closingWatchModeWhenSystemNeverAppliesTheSwitchKeepsRecoveryAvailable() throws {
    let fixture = try RecordingFixture(switchInputPerRecording: false)
    fixture.server.prepareManualInput()
    fixture.queue.sync {}
    fixture.state.device.withLock { $0.restoreDelayMS = nil }

    fixture.server.exitMode()
    fixture.queue.sync {}

    let failed = fixture.state.snapshot.withLock { $0 }
    #expect(failed.needsRecovery && failed.pending && failed.inputUID == InputDevices.inputUID)
    #expect(failed.feedback.contains("再次关闭手表收音"))
    #expect(failed.watchSwitchOn && failed.canToggleWatch)
    #expect(fixture.signals == [InputDevices.inputUID, "original"])
    fixture.state.device.withLock { $0.restoreDelayMS = 0 }
    fixture.server.exitMode()
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { !$0.prepared && !$0.pending && $0.inputUID == "original" })
}

@Test(arguments: ["original", "headset"])
func aLateMacInputChangeClearsTheRecoveryState(input: String) throws {
    let fixture = try RecordingFixture(switchInputPerRecording: false)
    fixture.server.prepareManualInput()
    fixture.queue.sync {}
    fixture.state.device.withLock { $0.restoreDelayMS = nil }
    fixture.server.exitMode()
    fixture.queue.sync {}
    #expect(fixture.state.snapshot.withLock { $0.needsRecovery && $0.pending })

    fixture.state.device.withLock { $0.input = input }
    _ = try fixture.request("/health", method: "GET", body: Data())
    #expect(fixture.pending)
    fixture.queue.sync { fixture.server.inputChanged() }

    #expect(fixture.state.snapshot.withLock {
        !$0.prepared && !$0.needsRecovery && !$0.pending && $0.inputUID == input && $0.feedback.isEmpty
    })
    #expect(fixture.signals == [InputDevices.inputUID, "original"])
}

@Test func manuallyChoosingAnotherInputWhileIdleReleasesWatchModeWithoutSwitchingItBack() throws {
    let fixture = try RecordingFixture(switchInputPerRecording: false)
    fixture.server.prepareManualInput()
    fixture.queue.sync {}
    #expect(fixture.pending)

    fixture.state.device.withLock { $0.input = "headset" }
    _ = try fixture.request("/health", method: "GET", body: Data())
    #expect(fixture.pending)
    fixture.queue.sync { fixture.server.inputChanged() }
    #expect(fixture.state.snapshot.withLock { !$0.prepared && !$0.pending && $0.inputUID == "headset" })
    #expect(fixture.signals == [InputDevices.inputUID])
    #expect(throws: ProtocolFailure.self) { try fixture.create() }

    fixture.server.prepareManualInput()
    fixture.server.exitMode()
    fixture.queue.sync {}
    #expect(fixture.signals == [InputDevices.inputUID, InputDevices.inputUID, "headset"])
}

@Test func losingTheOutputBeforeFirstBluetoothAudioNeverStartsDictation() async throws {
    let fixture = try RecordingFixture(switchInputPerRecording: false)
    fixture.server.prepareManualInput()
    fixture.queue.sync {}
    let playback = fixture.playback
    try fixture.queue.sync {
        let session = try fixture.server.beginBLE(lowLatencyRequested: false)
        playback.available.withLock { $0 = false }
        #expect(throws: ProtocolFailure.self) {
            try session.recording.append(offset: 0, payload: Data([1, 0, 2, 0]))
        }
        session.recording.fail("fixture: output route changed")
        fixture.server.failedBLE(id: session.id)
    }
    #expect(fixture.link == .armed)
    #expect(fixture.signals == [InputDevices.inputUID])
    #expect(fixture.pending)
}

@Test func bluetoothOpensOutputAfterSwitchingToTheWatchInput() throws {
    let fixture = try RecordingFixture(requireInputBeforeOutput: true)
    try fixture.queue.sync {
        let run = try fixture.server.beginBLE(lowLatencyRequested: false)
        #expect(fixture.signals == [InputDevices.inputUID])
        run.recording.fail("fixture disconnect before audio")
        fixture.server.failedBLE(id: run.id)
    }
    #expect(fixture.signals == [InputDevices.inputUID, "original"])
}

@Test func failedOutputAdmissionRestoresTheSelectedInput() throws {
    let fixture = try RecordingFixture(requireInputBeforeOutput: true)
    fixture.state.device.withLock { $0.canOpenOutput = false }
    #expect(throws: ProtocolFailure.self) {
        try fixture.queue.sync { try fixture.server.beginBLE(lowLatencyRequested: false) }
    }
    #expect(fixture.signals == [InputDevices.inputUID, "original"])
    #expect(!fixture.pending)
}

@Test func bluetoothDoesNotReportReadyAfterItsOutputHasFailed() throws {
    let fixture = try RecordingFixture(requireInputBeforeOutput: true)
    fixture.playback.available.withLock { $0 = false }
    #expect(throws: ProtocolFailure.self) {
        try fixture.queue.sync { try fixture.server.beginBLE(lowLatencyRequested: false) }
    }
    #expect(fixture.signals == [InputDevices.inputUID, "original"])
    #expect(!fixture.pending)
}

@Test func watchStartsTwoRecordingsAndRestoresOnlyTheInputItOwns() async throws {
    let fixture = try RecordingFixture()
    let target = InputDevices.inputUID
    #expect(fixture.signals.isEmpty)
    let key = UUID().uuidString
    let first = try fixture.create(key: key)
    #expect(try fixture.create(key: key) == first)
    try fixture.sendAudio(id: first)
    try await fixture.waitFor { fixture.link == .requested }
    #expect(fixture.signals == [target, "start"])
    #expect(try !fixture.stop(id: first))
    #expect(fixture.pending)
    #expect(fixture.signals == [target, "start"])
    fixture.playback.playTail()
    try await fixture.waitFor { try fixture.stop(id: first) }
    #expect(!fixture.pending)
    #expect(fixture.signals == [target, "start", "stop", "original"])

    let second = try fixture.create()
    try fixture.sendAudio(id: second)
    try await fixture.waitFor { fixture.link == .requested }
    fixture.state.device.withLock { $0.input = "manually-selected-headset" }
    #expect(try !fixture.stop(id: second))
    fixture.playback.playTail()
    try await fixture.waitFor { try fixture.stop(id: second) }
    #expect(!fixture.pending)
    #expect(fixture.state.device.withLock { $0.input } == "manually-selected-headset")
    #expect(fixture.signals == [target, "start", "stop", "original", target, "start", "stop"])
}

@Test func confirmedIdleRetriesOnceAndAllowsNextRecording() async throws {
    let fixture = try RecordingFixture(switchInputPerRecording: false)
    fixture.server.prepareManualInput()
    try await fixture.waitFor { fixture.pending }
    fixture.state.device.withLock { $0.confirmsStart = false }
    let id = try fixture.create()
    try fixture.sendAudio(id: id)
    try await fixture.waitFor { fixture.signals.filter { $0 == "start" }.count == 2 && fixture.link == .armed }
    #expect(fixture.state.snapshot.withLock { !$0.needsRecovery && $0.prepared })
    #expect(fixture.playback.scheduled == 0)
    fixture.state.device.withLock { $0.confirmsStart = true }
    _ = try fixture.create()
    try await fixture.waitFor { fixture.link == .requested }
}

@Test func preflightFailureRestoresInputAndLeavesNextRecordingAvailable() async throws {
    let fixture = try RecordingFixture()
    fixture.state.device.withLock { $0.canStart = false }
    _ = try fixture.create()
    try await fixture.waitFor { fixture.link == .armed && !fixture.pending }
    #expect(fixture.signals == [InputDevices.inputUID, "original"])
    fixture.state.device.withLock { $0.canStart = true }
    let next = try fixture.create()
    try fixture.sendAudio(id: next)
    try await fixture.waitFor { fixture.link == .requested }
    #expect(try !fixture.stop(id: next))
    fixture.playback.playTail()
    try await fixture.waitFor { try fixture.stop(id: next) }
}

@Test func failedRestoreNeverAcknowledgesCompletionAndCanBeRetried() async throws {
    let fixture = try RecordingFixture()
    fixture.state.device.withLock { $0.canRestore = false }
    let id = try fixture.create()
    try fixture.sendAudio(id: id)
    try await fixture.waitFor { fixture.link == .requested }
    #expect(try !fixture.stop(id: id))
    fixture.playback.playTail()
    try await fixture.waitFor {
        _ = try? fixture.stop(id: id)
        return fixture.link == .uncertain
    }
    #expect(fixture.pending)
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop"])
    #expect(throws: ProtocolFailure.self) { try fixture.stop(id: id) }
    fixture.state.device.withLock { $0.canRestore = true }
    fixture.server.exitMode()
    try await fixture.waitFor { fixture.link == .armed && !fixture.pending }
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop", "original"])
    #expect(throws: ProtocolFailure.self) { try fixture.stop(id: id) }
}

@Test func unconfirmedStopKeepsRecoveryRecordAndDoesNotToggleAgain() async throws {
    let fixture = try RecordingFixture()
    fixture.state.device.withLock { $0.confirmsStop = false }
    let id = try fixture.create()
    try fixture.sendAudio(id: id)
    try await fixture.waitFor { fixture.link == .requested }
    #expect(try !fixture.stop(id: id))
    fixture.playback.playTail()
    try await fixture.waitFor {
        _ = try? fixture.stop(id: id)
        return fixture.link == .uncertain
    }
    #expect(fixture.pending)
    #expect(throws: ProtocolFailure.self) { try fixture.stop(id: id) }
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop"])
}

@Test(arguments: [false, true]) func bluetoothDisconnectionBeforeFirstPCMAllowsNextRecordingWithoutAKeypress(manualMode: Bool) async throws {
    let fixture = try RecordingFixture(switchInputPerRecording: !manualMode)
    if manualMode {
        fixture.server.prepareManualInput()
        fixture.queue.sync {}
    }
    let cancelledID = try fixture.queue.sync {
        let session = try fixture.server.beginBLE(lowLatencyRequested: false)
        #expect(fixture.signals == [InputDevices.inputUID])
        session.recording.fail("fixture disconnect", audio: .drain)
        fixture.server.failedBLE(id: session.id)
        return session.id
    }
    #expect(fixture.signals == (manualMode ? [InputDevices.inputUID] : [InputDevices.inputUID, "original"]))
    #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("input-recovery.json").path) == manualMode)
    let next = try fixture.create()
    try fixture.sendAudio(id: next)
    try await fixture.waitFor { fixture.link == .requested }
    #expect(try !fixture.stop(id: next))
    fixture.playback.playTail()
    try await fixture.waitFor { try fixture.stop(id: next) }
    #expect(fixture.state.snapshot.withLock { $0.recordings.first { $0.id == cancelledID }?.session.state } == "failed")
    if manualMode {
        #expect(fixture.signals == [InputDevices.inputUID, "start", "stop"])
        fixture.server.exitMode()
        fixture.queue.sync {}
        #expect(!fixture.pending)
        #expect(fixture.signals.last == "original")
    }
}

@Test func bluetoothReconnectCompletesDespiteLateFailureFromPreviousRecording() async throws {
    let fixture = try RecordingFixture()
    let (previousID, next) = try fixture.queue.sync {
        let previous = try fixture.server.beginBLE(lowLatencyRequested: false)
        previous.recording.fail("fixture disconnect", audio: .drain)
        fixture.server.failedBLE(id: previous.id)
        let next = try fixture.server.beginBLE(lowLatencyRequested: false)
        try next.recording.append(offset: 0, payload: Data([1, 0, 2, 0]))
        return (previous.id, next)
    }
    try await fixture.waitFor { fixture.link == .requested }
    try fixture.queue.sync {
        fixture.server.failedBLE(id: previousID)
        try next.recording.markStopped(offset: 2)
        try next.recording.finish(expectedFrames: 2, peakQueueFrames: 0, watchElapsedMS: 10)
        fixture.server.uploadedBLE(id: next.id)
    }
    try await fixture.waitFor { fixture.link == .draining }
    #expect(fixture.signals == [InputDevices.inputUID, "original", InputDevices.inputUID, "start"])
    fixture.playback.playTail()
    try await fixture.waitFor { fixture.link == .ended }
    #expect(fixture.signals == [InputDevices.inputUID, "original", InputDevices.inputUID, "start", "stop", "original"])
    #expect(fixture.state.snapshot.withLock { snapshot in
        snapshot.recordings.first { $0.id == next.id }?.playback?.playedFrames
    } == 2)
}

@Test func bluetoothStopsOnlyAfterTailAndRestoresTheInput() async throws {
    let fixture = try RecordingFixture()
    let id = try fixture.queue.sync {
        let session = try fixture.server.beginBLE(lowLatencyRequested: false)
        #expect(fixture.signals == [InputDevices.inputUID])
        var encoder = BLEADPCM.Encoder()
        let encoded = try encoder.encode(Data([1, 0, 2, 0]))
        try session.recording.append(offset: 0, payload: encoded, compressed: true)
        try session.recording.markStopped(offset: 2)
        try session.recording.finish(expectedFrames: 2, peakQueueFrames: 2, watchElapsedMS: 10)
        fixture.server.uploadedBLE(id: session.id)
        return session.id
    }
    try await fixture.waitFor { fixture.link == .draining }
    #expect(fixture.signals == [InputDevices.inputUID, "start"])
    #expect(fixture.playback.scheduled == 2)
    fixture.playback.playTail()
    try await fixture.waitFor { fixture.link == .ended }
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop", "original"])
    #expect(!fixture.pending)
    #expect(fixture.state.snapshot.withLock { $0.recordings.first { $0.id == id }?.playback?.playedFrames } == 2)
}

@Test func watchAbortClosesTheConfirmedReaderAndRestoresTheInput() async throws {
    let fixture = try RecordingFixture()
    let key = UUID().uuidString
    let id = try fixture.create(key: key)
    try fixture.sendAudio(id: id)
    try await fixture.waitFor { fixture.link == .requested }
    _ = try fixture.request("/v1/sessions/abort", body: Data(), headers: ["Idempotency-Key": key])
    #expect(fixture.signals == [InputDevices.inputUID, "start"])
    #expect(fixture.playback.scheduled == 2)
    fixture.playback.playTail()
    try await fixture.waitFor { fixture.link == .ended }
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop", "original"])
    #expect(!fixture.pending)
    #expect(throws: ProtocolFailure.self) { try fixture.stop(id: id) }
}

@Test func bluetoothAbortDrainsReceivedFramesAndStopsTheConfirmedReader() async throws {
    let fixture = try RecordingFixture()
    let run = try fixture.queue.sync {
        let run = try fixture.server.beginBLE(lowLatencyRequested: false)
        try run.recording.append(offset: 0, payload: Data([1, 0, 2, 0]))
        return run
    }
    try await fixture.waitFor { fixture.link == .requested }
    fixture.queue.sync {
        run.recording.fail("蓝牙积压超限", audio: .drain)
        fixture.server.failedBLE(id: run.id)
    }
    #expect(fixture.signals == [InputDevices.inputUID, "start"])
    #expect(fixture.playback.scheduled == 2)
    fixture.playback.playTail()
    try await fixture.waitFor { fixture.link == .ended }
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop", "original"])
    #expect(!fixture.pending)
    #expect(!run.recording.metrics.complete)
}

@Test func cancellingAfterPostingStartStillDrainsAcceptedAudio() async throws {
    let fixture = try RecordingFixture()
    fixture.state.device.withLock { $0.confirmsStart = false }
    let key = UUID().uuidString
    let id = try fixture.create(key: key)
    try fixture.sendAudio(id: id)
    try await fixture.waitFor { fixture.signals.contains("start") }
    _ = try fixture.request("/v1/sessions/abort", body: Data(), headers: ["Idempotency-Key": key])
    #expect(fixture.playback.scheduled == 0)
    fixture.state.device.withLock { $0.isReading = true }
    try await fixture.waitFor { fixture.playback.scheduled == 2 }
    fixture.playback.playTail()
    try await fixture.waitFor { fixture.link == .ended }
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop", "original"])
    #expect(!fixture.pending)
}

@Test(arguments: [false, true])
func deviceRemovalDuringDictationFailsRecordingAndStopsOnlyOnce(bluetooth: Bool) async throws {
    let fixture = try RecordingFixture()
    let id: String
    if bluetooth {
        id = try fixture.queue.sync {
            let run = try fixture.server.beginBLE(lowLatencyRequested: false)
            try run.recording.append(offset: 0, payload: Data([1, 0, 2, 0]))
            return run.id
        }
    } else {
        id = try fixture.create()
        try fixture.sendAudio(id: id)
    }
    try await fixture.waitFor { fixture.link == .requested }
    fixture.queue.sync {
        fixture.server.audioDevicesChanged(outputOnline: true)
        #expect(fixture.link == .requested)
        fixture.server.audioDevicesChanged(outputOnline: false)
        fixture.server.audioDevicesChanged(outputOnline: false)
    }
    try await fixture.waitFor { fixture.link == .ended }
    #expect(fixture.signals == [InputDevices.inputUID, "start", "stop", "original"])
    #expect(fixture.state.snapshot.withLock { $0.recordings.first { $0.id == id }?.session.state } == "failed")
    fixture.queue.sync { fixture.server.audioDevicesChanged(outputOnline: true) }
    #expect(try fixture.create() != id)
}

@Test(arguments: [false, true])
func watchRetryRechecksUnknownStateWithoutLeavingMicrophoneMode(bluetooth: Bool) async throws {
    let fixture = try RecordingFixture(switchInputPerRecording: false)
    func start() throws {
        if bluetooth {
            try fixture.queue.sync {
                let session = try fixture.server.beginBLE(lowLatencyRequested: false)
                try session.recording.append(offset: 0, payload: Data([1, 0, 2, 0]))
            }
        } else {
            _ = try fixture.create()
        }
    }
    fixture.server.prepareManualInput()
    try await fixture.waitFor { fixture.pending }
    fixture.state.device.withLock {
        $0.confirmsStart = false
        $0.observationAvailable = false
    }
    try start()
    try await fixture.waitFor { fixture.link == .uncertain }
    #expect(fixture.signals == [InputDevices.inputUID, "start"])
    #expect(throws: ProtocolFailure.self) { try start() }
    fixture.state.device.withLock {
        $0.observationAvailable = true
        $0.isReading = true
    }
    #expect(throws: ProtocolFailure.self) { try start() }
    #expect(fixture.signals == [InputDevices.inputUID, "start"])
    fixture.state.device.withLock {
        $0.isReading = false
        $0.confirmsStart = true
    }
    try start()
    try await fixture.waitFor { fixture.link == .requested }
    #expect(fixture.signals == [InputDevices.inputUID, "start", "start"])
    #expect(fixture.state.snapshot.withLock { $0.prepared && !$0.needsRecovery })
}

@Test func remoteReturnCannotBlockTheNextBLERecording() async throws {
    let key = Data(repeating: 4, count: 32)
    let watch = try #require(ReturnChannel(key))
    let fixture = try RecordingFixture(switchInputPerRecording: false, key: key)
    let peer = UUID()
    fixture.server.prepareManualInput()
    try fixture.queue.sync {
        let challenge = try #require(fixture.server.returnChallenge(peer))
        let packet = try #require(watch.command(for: challenge))
        let receipt = try #require(fixture.server.receiveReturn(packet, peer: peer))
        #expect(watch.confirm(receipt, for: challenge))
        #expect(fixture.server.receiveReturn(packet, peer: peer) == nil)
        let second = try #require(fixture.server.returnChallenge(peer))
        fixture.server.forgetReturn(peer)
        let stale = try #require(watch.command(for: second))
        #expect(fixture.server.receiveReturn(stale, peer: peer) == nil)
    }
    let challenge = try fixture.request("/v1/return/challenge", body: Data())
    let command = try #require(watch.command(for: challenge))
    let reply = try fixture.request("/v1/return/press", body: command)
    #expect(watch.confirm(reply, for: challenge))
    #expect(throws: ProtocolFailure.self) { try fixture.request("/v1/return/press", body: command) }
    try fixture.queue.sync {
        let run = try fixture.server.beginBLE(lowLatencyRequested: false)
        var encoder = BLEADPCM.Encoder()
        let audio = try encoder.encode(Data([1, 0, 2, 0]))
        try run.recording.append(offset: 0, payload: audio, compressed: true)
        try run.recording.markStopped(offset: 2)
        try run.recording.finish(expectedFrames: 2, peakQueueFrames: 2, watchElapsedMS: 10)
        fixture.server.uploadedBLE(id: run.id)
    }
    try await fixture.waitFor { fixture.link == .draining }
    fixture.playback.playTail()
    try await fixture.waitFor { fixture.link == .ended }
    #expect(fixture.signals == [InputDevices.inputUID, "return", "return", "start", "stop"])
    fixture.server.exitMode()
    fixture.queue.sync { #expect(fixture.server.returnChallenge(peer) == nil) }
}

private extension RecordingFixture {
    func requestExit() async -> ReceiverCoordinator.QuitResult {
        await withCheckedContinuation { continuation in
            server.requestQuit(ending: nil) { continuation.resume(returning: $0) }
        }
    }
}

@Test(arguments: [true, false])
func quitRestoresBuiltInUnlessUserChangedInput(same: Bool) async throws {
    let f = try RecordingFixture(switchInputPerRecording: false)
    if same { f.state.device.withLock { $0.input = InputDevices.inputUID } }
    f.server.prepareManualInput()
    f.queue.sync {}
    #expect(f.pending)
    if !same { f.state.device.withLock { $0.input = "headset" } }
    let before = f.signals
    let result = await f.requestExit()
    #expect(result == .ready)
    #expect(!f.pending)
    #expect(f.signals == (same ? before + ["BuiltInMicrophoneDevice"] : before))
    #expect(f.state.device.withLock { $0.input } == (same ? "BuiltInMicrophoneDevice" : "headset"))
    #expect(!FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("input-recovery.json").path))
}

@Test func quitCanRetryAfterInputRestorationFails() async throws {
    let f = try RecordingFixture(switchInputPerRecording: false)
    f.server.prepareManualInput()
    f.queue.sync {}
    f.state.device.withLock { $0.canRestore = false }
    guard case .failed(let reason) = await f.requestExit() else { Issue.record("failure lost"); return }
    #expect(reason.contains("fixture offline"))
    #expect(f.pending)
    f.state.device.withLock { $0.canRestore = true }
    let result = await f.requestExit()
    #expect(result == .ready)
    #expect(!f.pending)
    #expect(f.signals == [InputDevices.inputUID, "original"])
}

@Test(arguments: [true, false])
func quitWaitsForTailThenStopsDictationOnce(alreadyStopped: Bool) async throws {
    let f = try RecordingFixture(switchInputPerRecording: false)
    f.server.prepareManualInput()
    f.queue.sync {}
    let id = try f.create()
    try f.sendAudio(id: id)
    try await f.waitFor { f.link == .requested }
    if alreadyStopped { _ = try f.stop(id: id) }
    let completed = Mutex<ReceiverCoordinator.QuitResult?>(nil)
    f.server.requestQuit(ending: alreadyStopped ? nil : id) { result in completed.withLock { $0 = result } }
    f.queue.sync {}
    #expect(completed.withLock { $0 } == nil)
    #expect(f.signals == [InputDevices.inputUID, "start"])
    #expect(throws: ProtocolFailure.self) { try f.create() }
    try await f.waitFor { f.playback.scheduled > 0 }
    f.playback.playTail()
    try await f.waitFor { completed.withLock { $0 } != nil }
    #expect(completed.withLock { $0 } == .ready)
    #expect(f.signals == [InputDevices.inputUID, "start", "stop", "original"])
}

@Test func customGlobalTargetFinishesBeforeSwitchingPreset() async throws {
    let f = try RecordingFixture(switchInputPerRecording: false)
    let profile = DictationProfile(bundle: "test.global", name: "Global", scope: .global, activate: false, key: .globe)
    f.server.configureDictation(.init(target: .custom(profile)))
    f.server.prepareManualInput()
    f.queue.sync {}
    #expect(f.queue.sync { f.server.watchMode } == Data([ReturnChannel.Action.manual.rawValue]))
    let id = try f.create()
    try f.sendAudio(id: id)
    try await f.waitFor { f.link == .requested }
    f.server.configureDictation(.init(target: .chatterfly))
    _ = try f.stop(id: id)
    #expect(f.signals == [InputDevices.inputUID, "start"])
    #expect(f.state.snapshot.withLock { $0.target } == .custom(profile))
    f.playback.playTail()
    try await f.waitFor { try f.stop(id: id) }
    #expect(f.state.snapshot.withLock { $0.target } == .chatterfly)
    #expect(f.signals == [InputDevices.inputUID, "start", "stop"])
}

@Test func watchChoiceAndHeldBLEDisconnectDrainThenNextRecording() async throws {
    let key = Data(repeating: 3, count: 32)
    let watch = try #require(ReturnChannel(key))
    let f = try RecordingFixture(switchInputPerRecording: false, key: key)
    f.server.prepareManualInput()
    try f.queue.sync {
        let status = f.server.watchStatus
        let page = try watch.openPage(Data(status.dropFirst()), binding: Data(status.prefix(1)))
        let token = try #require(page.items.last?.id)
        let peer = UUID()
        let challenge = try #require(f.server.returnChallenge(peer))
        let packet = try #require(watch.profileCommand(token, challenge: challenge))
        let ack = try #require(f.server.receiveReturn(packet, peer: peer))
        #expect(try watch.openPage(ack, binding: packet).active?.id == token)
        #expect(f.server.receiveReturn(packet, peer: peer) == nil)
    }
    var p = DictationProfile.presets()[1]
    p.hold = true
    f.server.configureDictation(.init(target: .custom(p)))
    let run = try f.queue.sync {
        let run = try f.server.beginBLE(lowLatencyRequested: false)
        try run.recording.append(offset: 0, payload: Data([1,0,2,0]))
        return run
    }
    try await f.waitFor { f.link == .requested }
    f.queue.sync {
        run.recording.fail("disconnect", audio: .drain)
        f.server.failedBLE(id: run.id)
    }
    #expect(f.signals == [InputDevices.inputUID, "start"])
    f.playback.playTail()
    try await f.waitFor { f.link == .ended }
    #expect(f.signals == [InputDevices.inputUID, "start","stop"])
    try f.queue.sync {
        let next = try f.server.beginBLE(lowLatencyRequested: false)
        #expect(next.id != run.id)
        next.recording.fail("end", audio: .drain)
        f.server.failedBLE(id: next.id)
    }
}

@Test(arguments: [false, true]) func r1UncertainExit(force: Bool) async throws {
    let f = try RecordingFixture(switchInputPerRecording: false)
    f.server.prepareManualInput()
    f.queue.sync {}
    f.state.device.withLock { $0.confirmsStop = false }
    let id = try f.create()
    try f.sendAudio(id: id)
    try await f.waitFor { f.link == .requested }
    _ = try f.stop(id: id)
    f.playback.playTail()
    try await f.waitFor { f.link == .uncertain }
    f.server.exitMode()
    f.queue.sync {}
    #expect(f.pending && f.link == .uncertain)
    #expect(f.signals == [InputDevices.inputUID, "start", "stop"])
    f.state.device.withLock { $0.observationAvailable = false }
    func quit(_ consent: String?) async -> ReceiverCoordinator.QuitResult {
        await withCheckedContinuation { continuation in
            f.server.requestQuit(ending: nil, consent: consent) { continuation.resume(returning: $0) }
        }
    }
    #expect(await quit("stale") == .risk(id))
    #expect(f.pending)
    if force {
        f.state.device.withLock { $0.input = "headset" }
        #expect(await quit(id) == .ready)
        #expect(f.state.device.withLock { $0.input == "headset" })
    } else {
        f.state.device.withLock { $0.isReading = false; $0.observationAvailable = true }
        f.server.exitMode()
        f.queue.sync {}
        #expect(!f.pending && f.signals.last == "original")
    }
    #expect(f.signals.filter { $0 == "stop" }.count == 1)
}

@Test(arguments: [true, false]) func r1SilentPlayback(holding: Bool) async throws {
    let f = try RecordingFixture(hold: holding)
    let id = try f.create()
    try f.sendAudio(id: id)
    try await f.waitFor { f.link == .requested }
    _ = try f.stop(id: id)
    let late = f.playback.callbacks
    f.queue.sync { f.server.startSessionClock() }
    #expect(!late.isEmpty)
    try await f.waitFor {
        return f.signals.contains("stop") && !f.pending
    }
    #expect(throws: ProtocolFailure.self) { try f.stop(id: id) }
    #expect(f.signals.filter { $0 == "stop" }.count == 1)
    #expect(f.state.snapshot.withLock { $0.recordings.first { $0.id == id }?.statusLabel == "播放失败" })
    let next = try f.create()
    try f.sendAudio(id: next)
    try await f.waitFor { f.link == .requested }
    late.forEach { $0() }
    #expect(try !f.stop(id: next))
    f.playback.playTail()
    try await f.waitFor { try f.stop(id: next) }
    #expect(f.signals.filter { $0 == "stop" }.count == 2)
}

@Test func r1LateSelection() throws {
    var input = "mic"
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mode = InputMode(journal: dir.appendingPathComponent("journal"), target: "virtual",
                         current: { input }, select: { if $0 != "virtual" { input = $0 } })
    #expect(throws: ProtocolFailure.self) { try mode.prepare() }
    #expect(mode.pending)
    #expect(try !mode.relinquishIfInputChanged())
    input = "virtual"
    try mode.restore()
    #expect(input == "mic" && !mode.pending)
}

@Test func r1DelayedReadback() throws {
    var input = "mic"
    var reads = 0
    var writes = 0
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mode = InputMode(journal: dir.appendingPathComponent("journal"), target: "watch", current: {
        reads += 1
        if reads == 4 { input = "watch" }
        return input
    }, select: { _ in writes += 1 })
    try mode.prepare()
    #expect(mode.pending && writes == 1 && input == "watch")
    input = "headset"
    try mode.restore()
    #expect(!mode.pending && input == "headset" && writes == 1)
}

@Test func r1InterruptedHoldStall() async throws {
    let f = try RecordingFixture(hold: true)
    let run = try f.queue.sync {
        let run = try f.server.beginBLE(lowLatencyRequested: false)
        try run.recording.append(offset: 0, payload: Data([1, 0, 2, 0]))
        return run
    }
    try await f.waitFor { f.link == .requested }
    f.queue.sync {
        f.server.startSessionClock()
        run.recording.fail("断连", audio: .drain)
        f.server.failedBLE(id: run.id)
    }
    try await f.waitFor { f.link == .ended }
    #expect(!run.recording.metrics.complete && !f.pending)
    #expect(f.signals == [InputDevices.inputUID, "start", "stop", "original"])
}

@Test(arguments: ["watch", "usb", "mic"])
func r1NeverAppliedDoesNotTrapQuit(later: String) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var input = "mic"
    var apply = false
    func make() -> InputMode {
        InputMode(journal: dir.appendingPathComponent("journal"), target: "watch",
                  current: { input }, select: { if apply { input = $0 } })
    }
    let original = make()
    #expect(throws: ProtocolFailure.self) { try original.prepare() }
    #expect(original.pending)
    let restarted = make()
    try restarted.restoreAfterWatchMode()
    #expect(!restarted.pending && input == "mic")
    apply = true
    input = later
    try make().recoverLateSelection()
    #expect(input == (later == "usb" ? "usb" : "mic"))
    try restarted.prepare()
    #expect(input == "watch")
    try restarted.restoreAfterWatchMode()
    #expect(!restarted.pending && input == (later == "usb" ? "usb" : "mic"))
}

@Test(arguments: [true, false])
func r1UnappliedRequestCanCloseOrQuit(quit: Bool) async throws {
    let f = try RecordingFixture(switchInputPerRecording: false)
    f.state.device.withLock { $0.selectionDelayMS = nil }
    f.server.prepareManualInput()
    f.queue.sync {}
    #expect(f.pending)
    if quit {
        #expect(await f.requestExit() == .ready)
    } else {
        f.server.exitMode()
        f.queue.sync {}
        #expect(!f.pending)
    }
    let journal = f.directory.appendingPathComponent("input-recovery.json")
    #expect(!FileManager.default.fileExists(atPath: journal.path))
    #expect(FileManager.default.fileExists(atPath: journal.appendingPathExtension("late").path))
    #expect(f.state.device.withLock { $0.input == "original" })
}

@Test func r2QueriesCannotDriveDrainOrRelease() async throws {
    let f = try RecordingFixture(hold: true)
    let id = try f.create()
    try f.sendAudio(id: id)
    try await f.waitFor { f.link == .requested }
    #expect(try !f.stop(id: id))
    f.playback.available.withLock { $0 = false }
    for _ in 0..<3 {
        _ = try f.request("/health", method: "GET", body: Data())
        #expect(try !f.stop(id: id))
    }
    #expect(f.link == .draining)
    #expect(f.signals == [InputDevices.inputUID, "start"])
    f.playback.available.withLock { $0 = true }
    f.playback.playTail()
    try await f.waitFor { f.link == .ended && !f.pending }
    #expect(f.signals == [InputDevices.inputUID, "start", "stop", "original"])
}

@Test func r2NoViewOrPollingNeededForWiFiThenInterruptedBLE() async throws {
    let f = try RecordingFixture(hold: true, observeUI: false)
    let id = try f.create()
    try f.sendAudio(id: id)
    #expect(try !f.stop(id: id))
    try await f.waitFor { f.playback.scheduled == 2 }
    let old = f.playback.callbacks
    f.playback.playTail()
    let first = [InputDevices.inputUID, "start", "stop", "original"]
    try await f.waitFor { f.signals == first }

    let run = try f.queue.sync {
        let run = try f.server.beginBLE(lowLatencyRequested: false)
        try run.recording.append(offset: 0, payload: Data([1, 0, 2, 0]))
        old.forEach { $0() }
        return run
    }
    try await f.waitFor { f.signals == first + [InputDevices.inputUID, "start"] }
    f.queue.sync {
        run.recording.fail("disconnect", audio: .drain)
        f.server.failedBLE(id: run.id)
    }
    try await f.waitFor { f.playback.scheduled == 2 }
    #expect(f.signals == first + [InputDevices.inputUID, "start"])
    f.playback.playTail()
    try await f.waitFor { f.signals == first + first }
    f.queue.sync {} // The device write precedes journal cleanup.
    #expect(!FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("input-recovery.json").path))
}

@Test(arguments: [false, true], [false, true])
func shutdownOwnsReleaseWithoutPlaybackCallbacks(late: Bool, hold: Bool) async throws {
    let f = try RecordingFixture(hold: hold)
    let id = try f.create()
    try f.sendAudio(id: id)
    try await f.waitFor { f.link == .requested }
    #expect(try !f.stop(id: id))
    let callbacks = f.playback.callbacks
    #expect(callbacks.count == 2)
    f.server.stop()
    f.queue.sync {}
    try await f.waitFor { f.link == .ended && !f.pending }
    #expect(f.signals == [InputDevices.inputUID, "start", "stop", "original"])
    f.queue.sync { f.server.startSessionClock() }
    let next = try f.create()
    try f.sendAudio(id: next)
    try await f.waitFor { f.link == .requested }
    if late { callbacks.forEach { $0() } }
    f.queue.sync {}
    #expect(f.link == .requested && f.signals.last == "start")
    #expect(try !f.stop(id: next))
    f.playback.playTail()
    try await f.waitFor { f.link == .ended && !f.pending }
    #expect(f.signals.filter { $0 == "stop" }.count == 2)
}

@Test func missingWatchChoiceKeepsCurrentAppUntilMacConsent() throws {
    let key = Data(repeating: 3, count: 32)
    let watch = try #require(ReturnChannel(key))
    let prompts = Mutex(0)
    let f = try RecordingFixture(watchAppReady: { _ in
        prompts.withLock { $0 += 1 }
        return false
    }, switchInputPerRecording: false, key: key)
    f.server.prepareManualInput()
    try f.queue.sync {
        let status = f.server.watchStatus
        let page = try watch.openPage(Data(status.dropFirst()), binding: Data(status.prefix(1)))
        let token = try #require(page.items.last?.id)
        let peer = UUID()
        let challenge = try #require(f.server.returnChallenge(peer))
        let packet = try #require(watch.profileCommand(token, challenge: challenge))
        #expect(f.server.receiveReturn(packet, peer: peer) == nil)
        #expect(f.server.receiveReturn(packet, peer: peer) == nil)
        #expect(prompts.withLock { $0 } == 1)
        #expect(f.state.snapshot.withLock { $0.target == .codex && $0.prepared })
        #expect(f.signals == [InputDevices.inputUID])
    }
}
