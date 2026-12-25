import Foundation
import CoreBluetooth
import Darwin
import CoreAudio
import OSLog
import Synchronization
import AuMicCore

/// Status files are observations. Keep one pending revision per file even if disk is slow.
private final class StatusFile<Value: Encodable & Equatable & Sendable>: Sendable {
    private struct State {
        var saved: Value?
        var writing: Value?
        var pending: Value?
    }
    private let state = Mutex(State())
    private let url: URL
    private let queue: DispatchQueue

    init(_ url: URL, on queue: DispatchQueue) {
        self.url = url
        self.queue = queue
    }

    func submit(_ value: Value) {
        let start = state.withLock { state -> Bool in
            if value == (state.pending ?? state.writing ?? state.saved) { return false }
            if state.writing != nil {
                state.pending = value == state.writing ? nil : value
                return false
            }
            state.writing = value
            return true
        }
        if start { queue.async { self.writePending() } }
    }

    private func writePending() {
        while let value = state.withLock({ $0.writing }) {
            let written: Bool
            do {
                try JSONEncoder().encode(value).write(to: url, options: .atomic)
                written = true
            } catch { written = false }
            let hasNext = state.withLock {
                if written { $0.saved = value }
                $0.writing = $0.pending
                $0.pending = nil
                return $0.writing != nil
            }
            if !hasNext { return }
        }
    }
}

struct ReceiverRecording: Identifiable, Sendable {
    let session: SessionSnapshot
    let playback: PlaybackSnapshot?
    let bluetooth: BLEAudioRecording.Metrics?

    var id: String { session.sessionID }
    var failed: Bool { session.state == "failed" || playback?.state == "failed" }
    var statusLabel: String {
        if playback?.state == "failed" { return "播放失败" }
        if session.state == "failed" { return "失败 · 部分音频" }
        guard session.state == "complete" else { return "持续接收中" }
        if let playback, playback.state != "drained" { return "等待播放" }
        return "已完成"
    }
}

struct ReceiverSnapshot: Sendable {
    var message = "准备接收程序…"
    var recordings: [ReceiverRecording] = []
    var route = "正在检查输入…"
    var prepared = false
    var pending = false
    var needsRecovery = false
    var online = false
    var inputUID = "未知"
    var inputName = "正在识别麦克风"
    var microphone: MicrophoneRoute = .blackHole
    var linkState: DictationLink.State = .disabled
    var feedback = ""
    var busy = false
    var automatic = true
    var target: DictationTarget = .codex
    var watchSwitchOn: Bool { prepared || needsRecovery }
    var canToggleWatch: Bool { !busy && (watchSwitchOn || (online && !pending)) }
    var recoveryTitle: String {
        linkState == .uncertain ? "无法确认 \(target.name) 听写状态" : "麦克风切换未完成"
    }
    var dictationSettingsLocked: Bool { busy || needsRecovery || linkState == .uncertain }
}

struct ReceiverDictationSettings: Equatable, Sendable {
    static let automaticKey = "AutomaticCodexDictation"
    static let shortcutKey = "P1Shortcut"
    static let bringForwardKey = "BringCodexForward"
    var automatic = true
    var shortcut = "⇧⌘D"
    var bringForward = false
    static let targetKey = "DictationTarget"
    var target: DictationTarget = .codex
    var shouldActivate: Bool {
        if case .custom(let p) = target { return !target.global && p.activate }
        return target == .codex && bringForward
    }

    static func saved(in defaults: UserDefaults) -> Self {
        let profiles = DictationProfile.list(defaults.data(forKey: DictationProfile.storage) ?? Data())
        let resolved = DictationTarget.resolve(defaults.string(forKey: targetKey) ?? "Codex", profiles: profiles)
        return Self(automatic: resolved != nil && (defaults.object(forKey: automaticKey) as? Bool ?? true),
             shortcut: defaults.string(forKey: shortcutKey) ?? "⇧⌘D",
             bringForward: defaults.bool(forKey: bringForwardKey),
             target: resolved ?? .codex)
    }
}

/// Revocation wins only before key injection. Once posted, keep observing so a
/// cancelled upload can still finish safely instead of abandoning an open reader.
private final class DictationStartPermit: Sendable {
    private enum State { case ready, revoked, posted }
    private let state = Mutex(State.ready)

    func post(_ send: () throws -> pid_t) throws -> pid_t {
        try state.withLock {
            guard $0 != .revoked else { throw CancellationError() }
            let pid = try send()
            $0 = .posted
            return pid
        }
    }
    func revoke() -> Bool {
        state.withLock {
            let neverPosted = $0 == .ready
            $0 = .revoked
            return neverPosted
        }
    }
}

/// Listener, connection parsers and store are confined to this queue.
final class ReceiverCoordinator: @unchecked Sendable {
    private static let timingLog = Logger(subsystem: "com.harry.aumic.mac", category: "DictationTiming")
    // All mutable session state belongs to the receiver queue.
    private let queue: DispatchQueue
    private var http: HTTPServer?
    private var stopped = false
    private var timer: DispatchSourceTimer?
    private var inputChangeListener: AudioObjectPropertyListenerBlock?
    private var outputDeviceObserver: OutputDeviceObserver?
    private var receiveActivity: (any NSObjectProtocol)?
    private var settings: ReceiverDictationSettings
    private var pendingSettings: ReceiverDictationSettings?
    private let endpointOverride: DictationEndpoint?
    private var inputLabel: (uid: String, name: String)?
    private var observationUID: String
    private var endpoint: DictationEndpoint {
        endpointOverride ?? .live(inputUID: observationUID, target: settings.target)
    }
    private var link = DictationLink(toggle: {})
    private var startedTarget: (pid: pid_t, reader: DictationAudioClient)?
    private var returnChannel: ReturnChannel?
    private let returnKeyFile: URL
    private let httpPeer = UUID()
    private let watchAppReady: @Sendable (ReceiverDictationSettings) -> Bool
    private let postReturn: @Sendable () -> Bool
    private var dictationTask: Task<Void, Never>?
    private var startPermit: DictationStartPermit?
    private var inputSessionID: String?
    private var interruptedStart: String?
    private var dictationFailures: [String: String] = [:]
    private var mode: InputMode
    private let makeMode: (String) -> InputMode
    private var configuredInputUID: String?
    private let managed: Bool
    private let switchInputPerRecording: Bool
    private var manualPrepared = false
    private var automatic: Bool { managed && settings.automatic }
    private var prepared: Bool { manualPrepared || (automatic && switchInputPerRecording) }
    private var listening = false
    private var feedback = ""
    private var saveDiagnostics: Bool
    private let forceTimingTrace = CommandLine.arguments.contains("--trace-timing")
    private let shortBufferOnBothTransports: Bool
    private let shortBufferOnBluetooth: Bool
    private let bluetooth = BLEAudioReceiver()
    private let archiveQueue: DispatchQueue
    private let store: SessionStore
    private let live: LiveOutputs?
    private let playbackStatus: StatusFile<[PlaybackSnapshot]>
    private let dictationStatus: StatusFile<[String: String]>
    private let token: String
    private let host: String
    private let port: UInt16
    private let update: @Sendable (ReceiverSnapshot) -> Void
    init(host: String, port: UInt16, token: String, directory: URL, outputUID: String? = nil,
         managed: Bool = false, saveDiagnostics: Bool = false, switchInputPerRecording: Bool = false,
         settings: ReceiverDictationSettings = ReceiverDictationSettings(),
         inputUID: String = InputDevices.inputUID, endpoint: DictationEndpoint? = nil,
         inputMode: InputMode? = nil, outputs: LiveOutputs? = nil,
         modeFactory: ((String) -> InputMode)? = nil,
         watchAppReady: @escaping @Sendable (ReceiverDictationSettings) -> Bool = { _ in true },
         postReturn: @escaping @Sendable () -> Bool = DictationShortcut.pressReturn,
         playbackBufferArguments: [String] = CommandLine.arguments,
         queue: DispatchQueue = DispatchQueue(label: "AuMic.receiver"),
         update: @escaping @Sendable (ReceiverSnapshot) -> Void) throws {
        self.queue = queue
        self.watchAppReady = watchAppReady
        self.postReturn = postReturn
        shortBufferOnBothTransports = playbackBufferArguments.contains("--d-short-buffer")
        shortBufferOnBluetooth = !playbackBufferArguments.contains("--ble-standard-buffer")
        self.managed = managed
        self.switchInputPerRecording = switchInputPerRecording
        self.saveDiagnostics = saveDiagnostics
        self.settings = settings
        self.endpointOverride = endpoint
        observationUID = inputUID
        let dataDirectory = directory.deletingLastPathComponent()
        returnKeyFile = dataDirectory.appendingPathComponent("return.key")
        let watcher = managed && Bundle.main.bundleIdentifier == "com.harry.aumic.mac"
            ? Bundle.main.executableURL.map { InputRecoveryWatcher(executable: $0, directory: dataDirectory) }
            : nil
        configuredInputUID = inputMode == nil ? inputUID : nil
        let factory: (String) -> InputMode = modeFactory ?? { uid in
            InputMode(journal: dataDirectory.appendingPathComponent("input-recovery.json"),
                                      target: uid, current: InputDevices.current, select: InputDevices.select,
                                      beforeSwitch: { try watcher?.arm(generation: $0) },
                                      afterRecovery: { watcher?.finish() })
        }
        makeMode = factory
        mode = inputMode ?? factory(inputUID)
        self.host = host; self.port = port; self.token = token; self.update = update
        let outputs = outputs ?? outputUID.map { LiveOutputs(deviceUID: $0) }
        live = outputs
        let statusQueue = DispatchQueue(label: "AuMic.receiver-status", qos: .utility)
        playbackStatus = StatusFile(dataDirectory.appendingPathComponent("playback-status.json"), on: statusQueue)
        dictationStatus = StatusFile(dataDirectory.appendingPathComponent("dictation-link-status.json"), on: statusQueue)
        let archive = DispatchQueue(label: "AuMic.recording-archive", qos: .utility)
        archiveQueue = archive
        store = try SessionStore(directory: directory, archiveQueue: archive, deferArchiveLifecycle: managed,
                                 consumerFactory: outputs.map { outputs in { try outputs.create(id: $0) } })
        if automatic { try link.arm() }
        outputs?.onPrepared = { [weak self] id, elapsed in
            self?.traceDictation("output_ready", id: id, elapsed: elapsed)
        }
        outputs?.onDrain = { [weak self] id in
            self?.queue.async { [weak self] in
                guard let self, !self.stopped, self.live?.activeSessionID == id else { return }
                self.advanceSession()
            }
        }
    }
    private var busy: Bool {
        isBusy(playback: live?.snapshots ?? [])
    }
    /// An active recording keeps the retention chosen at admission.
    func setSaveDiagnostics(_ enabled: Bool) {
        queue.async { [self] in
            saveDiagnostics = enabled
            publish(nil, sessions: store.snapshots, playback: live?.snapshots ?? [])
        }
    }
    private func isBusy(playback: [PlaybackSnapshot]) -> Bool {
        store.isReceiving || link.state == .starting || link.state == .stopping ||
            playback.contains { !["drained", "failed"].contains($0.state) }
    }
    private func startDictation(id: String) throws {
        guard automatic else { return }
        try mode.requireTargetInput(message: "Mac 输入已改选，请重新开启手表收音模式")
        try live?.validateOutput(id: id)
        guard try link.requestStart(id: id) else { return }
        startedTarget = nil
        interruptedStart = nil
        let permit = DictationStartPermit()
        startPermit = permit
        let settings = settings
        let endpoint = endpoint
        dictationTask = Task { @MainActor [weak self] in
            var postedAt: ContinuousClock.Instant?
            do {
                if settings.shouldActivate { try await endpoint.activate() }
                let baseline = try endpoint.observe()
                guard baseline.readers.isEmpty else {
                    throw ProtocolFailure(409, "听写应用已在收音，请先结束当前听写")
                }
                try Task.checkCancellation()
                let (pid, reader) = try await endpoint.startConfirmed(since: baseline, target: settings.target) {
                    let pid = try permit.post { try endpoint.start(settings.shortcut) }
                    postedAt = .now
                    return pid
                }
                self?.completeDictationStart(id: id, target: (pid, reader), error: nil, shortcutElapsed: postedAt?.duration(to: .now))
            } catch {
                if settings.target.holdsKey, postedAt != nil { DictationShortcut.held.finish() }
                self?.completeDictationStart(id: id, target: nil, error: error.localizedDescription,
                                             shortcutElapsed: postedAt?.duration(to: .now), confirmedIdle: (error as? DictationStartObservationError) == .idle)
            }
        }
    }
    private func completeDictationStart(id: String, target: (pid: pid_t, reader: DictationAudioClient)?, error: String?,
                                        shortcutElapsed: Duration?, confirmedIdle: Bool = false) {
        queue.async { [weak self] in
            guard let self, self.link.sessionID == id, self.link.state == .starting else { return }
            self.dictationTask = nil
            self.startPermit = nil
            self.startedTarget = target
            self.link.didStart(id: id, error: error, confirmed: error == nil)
            if let error {
                Self.timingLog.notice("Dictation start failed: \(error, privacy: .public)")
                self.dictationFailures[id] = error
                self.store.fail(id: id, reason: error)
                self.live?.cancel(id: id)
                if shortcutElapsed == nil || confirmedIdle {
                    do { try self.restoreInput(id: id); try self.link.arm(); self.feedback = error }
                    catch { self.feedback = "恢复原麦克风失败：\(error.localizedDescription)" }
                } else {
                    self.feedback = error
                    self.traceDictation("reader_unconfirmed", id: id, elapsed: shortcutElapsed)
                }
            } else {
                self.traceDictation("reader_confirmed", id: id, elapsed: shortcutElapsed)
                if self.interruptedStart == id { self.link.uploaded(id: id) }
                self.live?.setPlaybackAllowed(true, id: id)
            }
            self.interruptedStart = nil
            self.advanceSession()
        }
    }
    private func stopDictation(id: String, playbackFailed: Bool) {
        guard link.requestStop(id: id) else { return }
        traceDictation(playbackFailed ? "playback_failed" : "playback_finished", id: id)
        let option = settings.shortcut
        let endpoint = endpoint
        let holding = settings.target.holdsKey
        let target = startedTarget
        dictationTask = Task { @MainActor [weak self] in
            let failure: String?
            do {
                guard let target else { throw ProtocolFailure(409, "无法确认本段听写的音频客户端") }
                try Task.checkCancellation()
                if holding {
                    try endpoint.stop(option, target.pid)
                } else if case let observed = try endpoint.observe(), !observed.hasStopped(target.reader) {
                    guard observed.watchReaders == [target.reader] else {
                        throw ProtocolFailure(409, "听写应用的读麦状态已变化，请检查听写")
                    }
                    try endpoint.stop(option, target.pid)
                }
                try await endpoint.waitForStop(target.reader)
                failure = nil
            } catch { if holding { DictationShortcut.held.finish() }; failure = error.localizedDescription }
            self?.queue.async { [weak self] in
                guard let self, self.link.sessionID == id, self.link.state == .stopping else { return }
                self.dictationTask = nil
                var issue = failure
                if issue == nil {
                    self.traceDictation("reader_stopped", id: id)
                    do { try self.restoreInput(id: id) }
                    catch { issue = "恢复原麦克风失败：\(error.localizedDescription)" }
                }
                if let issue { self.dictationFailures[id] = issue }
                if playbackFailed && issue == nil {
                    self.feedback = "声音未完整播放，本段听写已停止"
                }
                self.link.didStop(id: id, error: issue, confirmed: issue == nil)
                self.advanceSession()
            }
        }
    }
    private func restoreInput(id: String) throws {
        guard inputSessionID == id else { return }
        let started = ContinuousClock.now
        if !manualPrepared { try mode.restore() }
        inputSessionID = nil
        if !manualPrepared { traceDictation("input_restored", id: id, operationStarted: started) }
    }
    private func traceDictation(_ phase: String, id: String, operationStarted: ContinuousClock.Instant) {
        traceDictation(phase, id: id, elapsed: operationStarted.duration(to: .now))
    }
    /// Called on the receiver queue. Explicit durations can end at the observed event on another executor.
    func traceDictation(_ phase: String, id: String, elapsed: Duration? = nil) {
        guard saveDiagnostics || forceTimingTrace else { return }
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let elapsed = elapsed.map(BLEAudioWire.milliseconds) ?? 0
        if forceTimingTrace {
            Self.timingLog.notice("AuMic timing phase=\(phase, privacy: .public) sessionID=\(id, privacy: .public) uptimeNs=\(uptime, privacy: .public) operationMs=\(elapsed, privacy: .public)")
        } else {
            Self.timingLog.info("Dictation timing phase=\(phase, privacy: .public) sessionID=\(id, privacy: .public) uptimeNs=\(uptime, privacy: .public) operationMs=\(elapsed, privacy: .public)")
        }
    }
    private func failDictation(id: String) {
        guard inputSessionID == id else { return }
        switch link.state {
        case .starting where link.sessionID == id:
            if interruptedStart == nil {
                interruptedStart = id
                if startPermit?.revoke() == true { dictationTask?.cancel() }
            }
        case .requested where link.sessionID == id:
            // Keep draining any PCM already accepted. The playback terminal state drives stop.
            link.uploaded(id: id)
        case .armed, .ended:
            // BLE never sent its first PCM, so no shortcut could have been posted.
            do { try restoreInput(id: id) }
            catch {
                inputSessionID = nil
                feedback = "恢复原麦克风失败：\(error.localizedDescription)"
            }
        default: break
        }
    }
    private func updateReceiveActivity(active: Bool) {
        if active, receiveActivity == nil {
            receiveActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Receive and drain Watch microphone audio"
            )
        } else if !active, let activity = receiveActivity {
            ProcessInfo.processInfo.endActivity(activity)
            receiveActivity = nil
        }
    }
    func configureDictation(_ settings: ReceiverDictationSettings) {
        queue.async { [self] in
            pendingSettings = settings
            advanceSession()
        }
    }
    private func applySettingsIfIdle(playback: [PlaybackSnapshot]) {
        guard let pendingSettings, !isBusy(playback: playback), !needsInputRecovery,
              link.state != .uncertain else { return }
        self.pendingSettings = nil
        guard pendingSettings != settings else { return }
        settings = pendingSettings
        startedTarget = nil
        link = DictationLink(toggle: {})
        if automatic { try? link.arm() }
        feedback = ""
    }
    private var needsInputRecovery: Bool { mode.pending && (!manualPrepared || link.state == .uncertain) }
    func prepareManualInput() {
        let requested = ContinuousClock.now
        queue.async { [self] in
            do {
                guard !quitting, managed, !prepared, !mode.pending else { return }
                guard let live else { throw ProtocolFailure(503, "请检查实时输出配置") }
                guard !busy else { throw ProtocolFailure(409, "请先停止录音并等待尾音") }
                if configuredInputUID != nil { _ = try InputDevices.virtual(live.deviceUID, scope: kAudioObjectPropertyScopeOutput) }
                try validateInput()
                let timingID = UUID().uuidString
                try prepareInput(id: timingID)
                manualPrepared = true
                // Optional per-mode authority. Missing/bad keys never prevent recording.
                returnChannel = (try? Data(contentsOf: returnKeyFile)).flatMap(ReturnChannel.init)
                feedback = ""
                traceDictation("manual_input_mode_ready", id: timingID, operationStarted: requested)
            } catch { feedback = error.localizedDescription }
            advanceSession()
        }
    }
    private func prepareInput(id: String) throws {
        try mode.prepare { step, started in
            self.traceDictation(step.rawValue, id: id, operationStarted: started)
        }
    }
    private func validateInput() throws {
        if let configuredInputUID {
            _ = try InputDevices.virtual(configuredInputUID, scope: kAudioObjectPropertyScopeInput)
        }
    }
    // A consent can only cover the session the user was warned about.
    private func leaveInputMode(consent: String?) throws -> String? {
        if link.state == .uncertain, let id = link.sessionID, consent != id {
            guard let observation = try? endpoint.observe(), observation.readers.isEmpty else {
                return id
            }
        }
        manualPrepared = false
        returnChannel = nil
        try mode.restoreAfterWatchMode()
        inputSessionID = nil
        if automatic { try link.arm() }
        startedTarget = nil
        feedback = ""
        return nil
    }
    func exitMode(consent: String? = nil, completion: (@Sendable (String?) -> Void)? = nil) {
        queue.async { [self] in
            var warning: String?
            defer { completion?(warning) }
            // Settle any pending device completion before checking the exit gate.
            advanceSession()
            guard !busy, link.state != .requested, link.state != .draining else {
                feedback = "请先停止录音并等待尾音"; advanceSession(); return
            }
            do { warning = try leaveInputMode(consent: consent) }
            catch { feedback = "无法切换麦克风，请在系统设置中选取可用输入，或再次关闭手表收音。" }
            advanceSession()
        }
    }

    enum QuitResult: Sendable, Equatable {
        case recording(String), risk(String), ready, failed(String)
    }
    private var quitting = false

    func requestQuit(ending confirmedID: String?, consent: String? = nil, completion: @escaping @Sendable (QuitResult) -> Void) {
        queue.async { [self] in
            // Confirmation applies to exactly one recording, even if the Watch restarted.
            if let id = store.capturingID, !bluetooth.hasStopMarker(for: id) {
                guard confirmedID == id else { completion(.recording(id)); return }
                store.interruptActive(reason: "用户在 Mac 结束收音并退出")
            }
            quitting = true
            finishQuit(consent: consent, until: .now.advanced(by: .seconds(10)), completion: completion)
        }
    }

    private func finishQuit(consent: String?, until deadline: ContinuousClock.Instant,
                            completion: @escaping @Sendable (QuitResult) -> Void) {
        advanceSession()
        if busy || link.state == .requested || link.state == .draining {
            guard ContinuousClock.now < deadline else {
                quitting = false
                completion(.failed("声音或听写还没结束。请检查听写应用，稍后重试。"))
                return
            }
            queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [self] in
                finishQuit(consent: consent, until: deadline, completion: completion)
            }
            return
        }
        do {
            if let id = try leaveInputMode(consent: consent) {
                quitting = false
                completion(.risk(id))
                return
            }
            advanceSession()
            completion(.ready)
        } catch {
            quitting = false
            feedback = "恢复原麦克风失败：\(error.localizedDescription)"
            advanceSession()
            completion(.failed(feedback))
        }
    }
    // The session clock has no dependency on a window, HTTP listener or BLE radio.
    func startSessionClock() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard timer == nil else { return }
        stopped = false
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.store.expire { self.bluetooth.timedOut(id: $0) }
            self.advanceSession()
        }
        self.timer = timer; timer.resume()
    }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            startSessionClock()
            if managed {
                observeInputChanges()
                do { try mode.recoverLateSelection() }
                catch { feedback = error.localizedDescription }
                observeOutput()
                bluetooth.start(server: self, queue: queue, token: token)
            }
            advanceSession()
            let http = HTTPServer(queue: queue, receiver: self)
            self.http = http
            http.start(host: host, port: port)

        }
    }

    private func observeOutput() {
        guard let live, timer != nil else { return }
        let uid = live.deviceUID
        outputDeviceObserver = OutputDeviceObserver(uid: uid, queue: queue) { [weak self] online in
            guard let self, self.live?.deviceUID == uid, self.timer != nil else { return }
            self.audioDevicesChanged(outputOnline: online)
        }
    }

    // The same serial queue owns admission, route changes and the playback graph.
    // Never tear down the Watch transport to change devices.
    func switchMicrophone(to route: MicrophoneRoute,
                          validate: @escaping @Sendable (MicrophoneRoute) throws -> Void = { try $0.validate() },
                          completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            var committed = false
            defer { advanceSession(); completion(committed) }
            guard !quitting, managed, let live, !busy, live.activeSessionID == nil,
                  !needsInputRecovery, link.state != .uncertain else {
                feedback = "请等本段收音和听写结束，或先恢复原麦克风"
                return
            }
            let previous = mode
            let wasPrepared = manualPrepared
            let next = makeMode(route.input)
            do {
                try validate(route)
                if wasPrepared {
                    try previous.requireTargetInput(message: "Mac 输入已更改，请重新开启收音")
                    try previous.restore()
                    manualPrepared = false
                    do {
                        try next.prepare()
                    } catch {
                        // A failed prepare can still own a recovery journal. Resolve it
                        // before trying the previous device, never overwrite that journal.
                        try next.restore()
                        try previous.prepare()
                        manualPrepared = true
                        throw error
                    }
                    manualPrepared = true
                }
                mode = next
                observationUID = route.input
                if configuredInputUID != nil { configuredInputUID = route.input }
                live.switchDevice(to: route.output)
                feedback = ""
                committed = true
                observeOutput()
            } catch {
                if !manualPrepared { returnChannel = nil }
                feedback = "未切换到" + route.name + "。" + error.localizedDescription
            }
        }
    }

    func inputChanged() {
        dispatchPrecondition(condition: .onQueue(queue))
        do { try mode.recoverLateSelection() }
        catch { feedback = error.localizedDescription }
        advanceSession()
    }

    private func observeInputChanges() {
        var property = InputDevices.address(kAudioHardwarePropertyDefaultInputDevice)
        let callback: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.timer != nil else { return }
            self.inputChanged()
        }
        if AudioObjectAddPropertyListenerBlock(InputDevices.system, &property, queue, callback) == noErr {
            inputChangeListener = callback
        }
    }
    /// Runs on the receiver queue, including when only the unplayed tail is left.
    func audioDevicesChanged(outputOnline: Bool) {
        if !outputOnline, let id = live?.activeSessionID {
            live?.cancel(id: id)
            store.fail(id: id, reason: "虚拟音频输出已离线")
        }
        advanceSession()
    }
    func interruptForSleep() {
        queue.async { [self] in
            guard store.isReceiving else { return }
            store.interruptActive(reason: "Mac 即将睡眠，录音未完成")
            advanceSession("Mac 即将睡眠，正在收尾")
        }
    }
    func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            // Internal shutdown discards outstanding playback. Keep the confirmed
            // reader's single stop task alive, including an in-flight start result.
            if let id = live?.activeSessionID { live?.cancel(id: id) }
            returnChannel = nil
            bluetooth.stop()
            outputDeviceObserver = nil
            if let inputChangeListener {
                var property = InputDevices.address(kAudioHardwarePropertyDefaultInputDevice)
                AudioObjectRemovePropertyListenerBlock(InputDevices.system, &property, queue, inputChangeListener)
                self.inputChangeListener = nil
            }
            timer?.cancel(); timer = nil
            http?.stop(); http = nil; listening = false
            store.expire(all: true); advanceSession("服务已停止")
        }
    }
    // The upper label owns mode feedback; the lower label retains receiver events only.
    static func receiverEvent(_ message: String?, managed: Bool, link: DictationLink) -> String {
        if managed || link.state == .disabled { return message ?? "" }
        return [message, link.detail].compactMap { $0 }.joined(separator: " · ")
    }
    // Called only for mutations, device events, playback progress and clock ticks.
    private func advanceSession(_ message: String? = nil, pollBluetooth: Bool = true) {
        dispatchPrecondition(condition: .onQueue(queue))
        store.checkArchive()
        let activeID = live?.activeSessionID
        live?.advance()
        let playback = live?.snapshots ?? []
        if let activeID, let failed = playback.last, failed.sessionID == activeID, failed.state == "failed" {
            store.fail(id: activeID, reason: failed.error ?? "实时输出失败")
            failDictation(id: activeID)
        }
        let sessions = store.snapshots
        if let id = inputSessionID, sessions.contains(where: { $0.sessionID == id && $0.state == "failed" }) {
            failDictation(id: id)
        }
        if let id = link.sessionID, link.state == .draining,
           let item = playback.first(where: { $0.sessionID == id }), item.state == "drained" || item.state == "failed" {
            stopDictation(id: id, playbackFailed: item.state == "failed")
        }
        if pollBluetooth { bluetooth.poll(sessions: sessions, playback: playback, link: link) }
        applySettingsIfIdle(playback: playback)
        updateReceiveActivity(active: timer != nil && isBusy(playback: playback))
        if !dictationFailures.isEmpty {
            let retained = Set(sessions.map(\.sessionID))
            dictationFailures = dictationFailures.filter { retained.contains($0.key) }
        }
        if saveDiagnostics {
            playbackStatus.submit(playback)
            dictationStatus.submit(["state": link.state.rawValue, "sessionID": link.sessionID ?? "", "detail": link.detail])
        }
        if managed {
            let current = try? mode.currentInput()
            if let current, current != mode.target, mode.pending,
               link.state != .uncertain, !isBusy(playback: playback) {
                do {
                    if try mode.relinquishIfInputChanged() {
                        let changedWhilePrepared = manualPrepared
                        manualPrepared = false
                        returnChannel = nil
                        inputSessionID = nil
                        startedTarget = nil
                        if automatic { try link.arm() }
                        feedback = changedWhilePrepared ? "已保留当前麦克风。要继续用手表，请重新开启手表收音模式。" : ""
                    }
                } catch { feedback = error.localizedDescription }
            }
            let uid = current ?? "未知"
            if inputLabel?.uid != uid {
                inputLabel = (uid, InputDevices.displayName(uid))
            }
        }
        publish(message, sessions: sessions, playback: playback)
    }

    // Queries can refresh the view without advancing a recording or changing a route.
    private func publish(_ message: String?, sessions: [SessionSnapshot], playback: [PlaybackSnapshot]) {
        let playbackByID = Dictionary(uniqueKeysWithValues: playback.map { ($0.sessionID, $0) })
        let bluetoothByID = bluetooth.metricsBySession
        let recordings = sessions.map { session in
            ReceiverRecording(session: session, playback: playbackByID[session.sessionID], bluetooth: bluetoothByID[session.sessionID])
        }
        var snapshot = ReceiverSnapshot(message: Self.receiverEvent(message, managed: managed, link: link), recordings: recordings)
        if managed {
            let state = !prepared && link.state != .uncertain ? "手表收音模式已关闭"
                : automatic ? link.detail : "手表收音模式已开启"
            snapshot.inputName = inputLabel?.name ?? "暂时无法识别麦克风"
            snapshot.route = [feedback, listening ? "Wi-Fi 在线" : "Wi-Fi 离线", bluetooth.message, "输入 " + snapshot.inputName, state]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            snapshot.prepared = prepared
            snapshot.pending = mode.pending
            snapshot.needsRecovery = needsInputRecovery
            snapshot.online = timer != nil
            snapshot.inputUID = inputLabel?.uid ?? "未知"
            if let live { snapshot.microphone = MicrophoneRoute(input: mode.target, output: live.deviceUID) }
            snapshot.linkState = link.state
            snapshot.feedback = feedback
            snapshot.busy = isBusy(playback: playback)
            snapshot.automatic = automatic
            snapshot.target = settings.target
        }
        update(snapshot)
    }

    private func publish(_ message: String) {
        publish(message, sessions: store.snapshots, playback: live?.snapshots ?? [])
    }

    func httpState(online: Bool?, message: String?) {
        if let online { listening = online }
        if let message { publish(message) }
    }

    func route(_ r: HTTPRequest) throws -> Data {
        dispatchPrecondition(condition: .onQueue(queue))
        let encoder = JSONEncoder()
        if r.method == "GET", r.path == "/health" {
            let challenge = r.headers[Health.addressChallengeHeader.lowercased()].flatMap(UUID.init(uuidString:))
            publish("收到健康检查 · \(Date().formatted(date: .omitted, time: .standard))")
            return try encoder.encode(Health(available: true, addressProof: challenge.map { Health.proveAddress($0, token: token) }))
        }
        guard r.headers["authorization"] == "Bearer \(token)" else { throw ProtocolFailure(401, "认证失败，请重新准备Watch配置") }
        guard r.method == "POST" else { throw ProtocolFailure(405, "需要POST") }
        if r.path == "/v1/mode", r.body.isEmpty { return watchStatus }
        if r.path == "/v1/return/challenge", r.body.isEmpty, let data = returnChallenge(httpPeer) { return data }
        if r.path == "/v1/return/press", let data = receiveReturn(r.body, peer: httpPeer) { return data }
        let parts = r.path.split(separator: "/").map(String.init)
        let decoder = JSONDecoder()
        if parts == ["v1", "sessions"] {
            guard let key = r.headers["idempotency-key"], let spec = try? decoder.decode(AudioSpec.self, from: r.body) else { throw ProtocolFailure(400, "会话参数无效") }
            let result = try createSession(key: key, spec: spec)
            return try encoder.encode(result)
        }
        if parts == ["v1", "sessions", "abort"], r.body.isEmpty, let key = r.headers["idempotency-key"] {
            try store.abort(creationKey: key)
            advanceSession()
            return Data("{}".utf8)
        }
        guard parts.count >= 4, parts[0] == "v1", parts[1] == "sessions", UUID(uuidString: parts[2]) != nil else { throw ProtocolFailure(404, "路径不存在") }
        if parts.count == 5, parts[3] == "chunks", let sequence = Int(parts[4]),
           let start = Int(r.headers["x-start-frame"] ?? ""), let frames = Int(r.headers["x-frame-count"] ?? "") {
            let result = try store.append(id: parts[2], sequence: sequence, start: start, frames: frames, body: r.body, queueFrames: Int(r.headers["x-queue-frames"] ?? "0") ?? -1)
            advanceSession("正在接收音频")
            return try encoder.encode(result)
        }
        if parts.count == 4, parts[3] == "stop", let stop = try? decoder.decode(StopRequest.self, from: r.body) {
            let id = parts[2]
            let waitsForPlayback = r.headers["x-wait-for-playback"] == "1"
            let result: Acknowledgement
            if let receipt = try store.stopReceipt(id: id, request: stop), waitsForPlayback || receipt.complete {
                result = receipt
            } else {
                // Older clients require a synchronous archive acknowledgement.
                result = try store.stop(id: id, request: stop, allowPendingArchive: waitsForPlayback)
                link.uploaded(id: id)
                advanceSession("接收完成")
            }
            if waitsForPlayback, let live {
                let output = live.snapshots.first { $0.sessionID == id }
                if output?.state == "failed", let error = output?.error {
                    throw ProtocolFailure(503, error)
                }
                if let failure = dictationFailures[id] { throw ProtocolFailure(409, failure) }
                if link.sessionID == id, link.state == .uncertain { throw ProtocolFailure(409, link.detail) }
                return try encoder.encode(Acknowledgement(ack: result.ack, totalFrames: result.totalFrames,
                                                           complete: result.complete && output?.state == "drained" &&
                                                            (link.sessionID != id || link.state == .ended)))
            }
            return try encoder.encode(result)
        }
        throw ProtocolFailure(400, "请求参数无效")
    }
    func beginBLE(lowLatencyRequested: Bool) throws -> (id: String, recording: BLEAudioRecording) {
        let id = try createSession(key: UUID().uuidString, spec: AudioSpec(), bluetooth: true).sessionID
        let sink = BLESessionSink(store: store, id: id) { [weak self] in
            guard let self else { throw ProtocolFailure(503, "Mac 接收服务已停止") }
            try self.startDictation(id: id)
        }
        return (id, BLEAudioRecording(file: store.directory.appendingPathComponent(id + ".wav"), sink: sink,
                                      saveDiagnostics: saveDiagnostics, lowLatencyRequested: lowLatencyRequested,
                                      metricsQueue: managed ? archiveQueue : nil,
                                      endIncomplete: sink.endIncomplete(reason:audio:)))
    }

    func returnChallenge(_ peer: UUID) -> Data? {
        guard manualPrepared, let challenge = returnChannel?.issue(for: peer), !challenge.isEmpty else { return nil }
        return challenge
    }

    private var watchTargets: [DictationTarget] {
        let saved = DictationProfile.list(UserDefaults.standard.data(forKey: DictationProfile.storage) ?? Data())
        return ["Codex", "Chatterfly"].compactMap { DictationTarget.resolve($0, profiles: saved) }
            + saved.filter { !["Codex", "Chatterfly"].contains($0.identity) }.map(DictationTarget.custom)
    }
    private func item(_ target: DictationTarget) -> WatchChoice {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let identity: String
        if case .custom(let p) = target { identity = (try? encoder.encode(p).base64EncodedString()) ?? p.identity }
        else { identity = target.rawValue }
        return WatchChoice(identity, target == .codex ? "Codex 听写" : target.name)
    }
    private var watchPages: [WatchPage] {
        returnChannel?.pages(watchTargets.map(item), active: automatic ? item(settings.target) : nil) ?? []
    }
    var watchStatus: Data {
        let mode = watchMode
        guard manualPrepared, let page = watchPages.first, let payload = try? returnChannel?.seal(page, binding: mode) else { return mode }
        return mode + payload
    }
    // Never hold the BLE/HTTP reply open for a modal Mac prompt. A missing
    // application leaves the old choice intact until the user acts on the Mac.
    private func applyWatchChoice(_ choice: ReceiverDictationSettings) -> Bool {
        guard !choice.automatic || watchAppReady(choice) else { return false }
        pendingSettings = choice
        advanceSession()
        guard settings == choice else { return false }
        if Bundle.main.bundleIdentifier == "com.harry.aumic.mac" {
            UserDefaults.standard.set(choice.target.rawValue, forKey: ReceiverDictationSettings.targetKey)
            UserDefaults.standard.set(choice.automatic, forKey: ReceiverDictationSettings.automaticKey)
        }
        return true
    }
    func receiveReturn(_ packet: Data, peer: UUID) -> Data? {
        guard !quitting, manualPrepared, !busy, !needsInputRecovery, pendingSettings == nil else { return nil }
        let pages = watchPages
        let targets = watchTargets
        if let reply = returnChannel?.acceptProfile(packet, peer: peer,
            options: targets.map { item($0).id } + pages.compactMap(\.next), execute: { token in
            if let i = pages.firstIndex(where: { $0.next == token }), i+1 < pages.count { return pages[i+1] }
            guard let target = targets.first(where: { item($0).id == token }) else { return nil }
            var choice = settings
            choice.target = target
            choice.automatic = true
            return applyWatchChoice(choice) ? watchPages.first : nil
        }) { return reply }
        return returnChannel?.accept(packet, from: peer) { action in
            guard !quitting, manualPrepared, !busy, !needsInputRecovery, pendingSettings == nil else { return false }
            if action == .enter { return postReturn() }
            var choice = settings
            choice.automatic = action != .manual
            if choice.automatic {
                let id = action == .codex ? "Codex" : "Chatterfly"
                guard let preset = targets.first(where: { $0.rawValue == id && $0.bundle == (action == .codex ? DictationTarget.codex.bundle : DictationTarget.chatterfly.bundle) }) else { return false }
                choice.target = preset
            }
            return applyWatchChoice(choice)
        }
    }

    var watchMode: Data {
        // Legacy watches can only name the two presets. Show their generic microphone page.
        let action: ReturnChannel.Action
        switch settings.target {
        case .codex where automatic: action = .codex
        case .chatterfly where automatic: action = .chatterfly
        default: action = .manual
        }
        return Data([manualPrepared ? action.rawValue : 0])
    }

    func forgetReturn(_ peer: UUID) { returnChannel?.invalidate(peer) }

    func uploadedBLE(id: String) {
        guard live?.activeSessionID == id || inputSessionID == id else { return }
        link.uploaded(id: id)
        advanceSession()
    }

    func failedBLE(id: String) {
        guard live?.activeSessionID == id || inputSessionID == id else { return }
        failDictation(id: id)
        // BLE may itself be reporting a poll failure. Do not poll it recursively.
        advanceSession(pollBluetooth: false)
    }

    // Both transports retry through this gate. Replaying an existing HTTP key
    // must not re-arm dictation or switch the input a second time.
    private func admitNewRecording() throws {
        guard !quitting, prepared else { throw ProtocolFailure(409, "请先在 Mac 进入手表收音模式") }
        if manualPrepared {
            try mode.requireTargetInput(message: "Mac 输入已改选，请退出后重新进入手表收音模式")
        }
        if automatic {
            if link.state == .uncertain, !busy {
                // A new Watch start is an explicit retry. Recheck before posting any toggle.
                let observed = try endpoint.observe()
                guard observed.readers.isEmpty else {
                    throw ProtocolFailure(409, "听写应用仍在收音，请先结束听写再在手表重试")
                }
                if let previous = inputSessionID { try restoreInput(id: previous) }
                try link.arm()
                feedback = ""
            }
            guard link.state != .uncertain, !mode.pending || manualPrepared else {
                throw ProtocolFailure(409, "请等待上一段结束，或在 AuMic 处理待恢复的输入")
            }
            guard !busy else { throw ProtocolFailure(409, "请等待上一段结束") }
            guard endpoint.trusted() else {
                feedback = "请在 AuMic 设置中授权发送听写快捷键"
                advanceSession()
                throw ProtocolFailure(403, feedback)
            }
            guard live != nil else { throw ProtocolFailure(503, "请检查虚拟音频输出") }
            try validateInput()
        }
    }

    private func createSession(key: String, spec: AudioSpec, bluetooth: Bool = false) throws -> SessionCreated {
        let existing = store.snapshot(createdWith: key)
        if existing == nil, managed { try admitNewRecording() }
        let transport: SessionStore.Transport = bluetooth ? .bluetooth : .wifi
        var admittedInputSessionID: String?
        let result: SessionCreated
        do {
            result = try store.create(key: key, spec: spec, transport: transport, saveRecording: saveDiagnostics) { [self] id in
                guard automatic else { return }
                // Changing the default input can reconfigure an already-running AVAudioEngine.
                // Bind playback to the virtual output only after the new input is in use.
                if !manualPrepared {
                    let started = ContinuousClock.now
                    try prepareInput(id: id)
                    traceDictation("input_switched", id: id, operationStarted: started)
                }
                inputSessionID = id
                admittedInputSessionID = id
            }
        } catch {
            if let admittedInputSessionID {
                do { try restoreInput(id: admittedInputSessionID) }
                catch {
                    inputSessionID = nil
                    feedback = "恢复原麦克风失败：\(error.localizedDescription)"
                }
                advanceSession()
            }
            throw error
        }
        if let existing {
            if existing.state == "failed" || dictationFailures[result.sessionID] != nil {
                throw ProtocolFailure(409, dictationFailures[result.sessionID] ?? existing.error ?? "会话已失败")
            }
            return result
        }
        let shortBuffer = shortBufferOnBothTransports || (bluetooth && shortBufferOnBluetooth)
        live?.configurePlayback(id: result.sessionID, dictation: automatic, shortBuffer: shortBuffer)
        if automatic {
            feedback = ""
        }
        advanceSession("会话已创建，等待音频")
        if let failed = store.snapshot(createdWith: key), failed.state == "failed" {
            throw ProtocolFailure(503, failed.error ?? "音频输出未就绪")
        }
        if automatic && !bluetooth {
            do { try startDictation(id: result.sessionID) }
            catch { store.fail(id: result.sessionID, reason: error.localizedDescription); advanceSession(); throw error }
        }
        return result
    }


}
