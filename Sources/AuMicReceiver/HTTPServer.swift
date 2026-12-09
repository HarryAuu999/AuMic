import Foundation
import Darwin
import CoreAudio
import Network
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
    var linkState: DictationLink.State = .disabled
    var feedback = ""
    var busy = false
    var automatic = true
    var dictationSettingsLocked: Bool { busy || needsRecovery || linkState == .uncertain }
}

struct ReceiverDictationSettings: Equatable, Sendable {
    static let automaticKey = "AutomaticCodexDictation"
    static let shortcutKey = "P1Shortcut"
    static let bringForwardKey = "BringCodexForward"
    var automatic = true
    var shortcut = "⇧⌘D"
    var bringForward = false

    static func saved(in defaults: UserDefaults) -> Self {
        Self(automatic: defaults.object(forKey: automaticKey) as? Bool ?? true,
             shortcut: defaults.string(forKey: shortcutKey) ?? "⇧⌘D",
             bringForward: defaults.bool(forKey: bringForwardKey))
    }
}

/// Revocation wins only before key injection. Once posted, keep observing so a
/// cancelled upload can still finish safely instead of abandoning an open reader.
private final class DictationStartPermit: Sendable {
    private enum State { case ready, revoked, posted }
    private let state = Mutex(State.ready)

    func post(_ send: () throws -> pid_t) throws -> pid_t {
        try state.withLock {
            guard $0 == .ready else { throw CancellationError() }
            let pid = try send()
            $0 = .posted
            return pid
        }
    }
    func revoke() -> Bool {
        state.withLock {
            guard $0 == .ready else { return false }
            $0 = .revoked
            return true
        }
    }
}

/// Listener, connection parsers and store are confined to this queue.
final class HTTPServer: @unchecked Sendable {
    private static let timingLog = Logger(subsystem: "com.harry.aumic.mac", category: "DictationTiming")
    // Sendability is limited to this queue-owned Network.framework adapter; audio code uses actors/value copies.
    private let queue: DispatchQueue
    private var listener: NWListener?
    private var timer: DispatchSourceTimer?
    private var inputChangeListener: AudioObjectPropertyListenerBlock?
    private var outputDeviceObserver: OutputDeviceObserver?
    private var receiveActivity: (any NSObjectProtocol)?
    private struct Connection {
        let network: NWConnection
        let timeout: DispatchSourceTimer
    }
    private var connections: [UUID: Connection] = [:]
    private var settings: ReceiverDictationSettings
    private var pendingSettings: ReceiverDictationSettings?
    private let endpoint: DictationEndpoint
    private var link = DictationLink(toggle: {})
    private var startedTarget: (pid: pid_t, reader: DictationAudioClient)?
    private var dictationTask: Task<Void, Never>?
    private var startPermit: DictationStartPermit?
    private var inputSessionID: String?
    private var interruptedStart: String?
    private var dictationFailures: [String: String] = [:]
    private let mode: InputMode
    private let configuredInputUID: String?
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
         playbackBufferArguments: [String] = CommandLine.arguments,
         queue: DispatchQueue = DispatchQueue(label: "AuMic.receiver"),
         update: @escaping @Sendable (ReceiverSnapshot) -> Void) throws {
        self.queue = queue
        shortBufferOnBothTransports = playbackBufferArguments.contains("--d-short-buffer")
        shortBufferOnBluetooth = !playbackBufferArguments.contains("--ble-standard-buffer")
        self.managed = managed
        self.switchInputPerRecording = switchInputPerRecording
        self.saveDiagnostics = saveDiagnostics
        self.settings = settings
        self.endpoint = endpoint ?? .codex(inputUID: inputUID)
        let dataDirectory = directory.deletingLastPathComponent()
        let watcher = managed && Bundle.main.bundleIdentifier == "com.harry.aumic.mac"
            ? Bundle.main.executableURL.map { InputRecoveryWatcher(executable: $0, directory: dataDirectory) }
            : nil
        configuredInputUID = inputMode == nil ? inputUID : nil
        mode = inputMode ?? InputMode(journal: dataDirectory.appendingPathComponent("input-recovery.json"),
                                      target: inputUID, current: InputDevices.current, select: InputDevices.select,
                                      beforeSwitch: { try watcher?.arm(generation: $0) },
                                      afterRecovery: { watcher?.finish() })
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
                guard let self, self.timer != nil, self.live?.activeSessionID == id else { return }
                self.publish(nil)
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
            publish(nil)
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
                if settings.bringForward { try await endpoint.activate() }
                let baseline = try endpoint.observe()
                guard baseline.watchReaders.isEmpty else {
                    throw ProtocolFailure(409, "Codex 已在读取手表声音，请先结束当前听写")
                }
                try Task.checkCancellation()
                let pid = try permit.post { try endpoint.start(settings.shortcut) }
                postedAt = .now
                let reader = try await endpoint.waitForReader(since: baseline)
                self?.completeDictationStart(id: id, target: (pid, reader), error: nil, shortcutElapsed: postedAt?.duration(to: .now))
            } catch {
                self?.completeDictationStart(id: id, target: nil, error: error.localizedDescription,
                                             shortcutElapsed: postedAt?.duration(to: .now))
            }
        }
    }
    private func completeDictationStart(id: String, target: (pid: pid_t, reader: DictationAudioClient)?, error: String?,
                                        shortcutElapsed: Duration?) {
        queue.async { [weak self] in
            guard let self, self.link.sessionID == id, self.link.state == .starting else { return }
            self.dictationTask = nil
            self.startPermit = nil
            self.startedTarget = target
            self.link.didStart(id: id, error: error, confirmed: error == nil)
            if let error {
                self.dictationFailures[id] = error
                self.store.fail(id: id, reason: error)
                self.live?.cancel(id: id)
                if shortcutElapsed == nil {
                    do { try self.restoreInput(id: id); try self.link.arm(); self.feedback = error }
                    catch { self.feedback = "恢复原麦克风失败：\(error.localizedDescription)" }
                } else { self.traceDictation("reader_unconfirmed", id: id, elapsed: shortcutElapsed) }
            } else {
                self.traceDictation("reader_confirmed", id: id, elapsed: shortcutElapsed)
                if self.interruptedStart == id { self.link.uploaded(id: id) }
                self.live?.setPlaybackAllowed(true, id: id)
            }
            self.interruptedStart = nil
            self.publish(nil)
        }
    }
    private func stopDictation(id: String, playbackFailed: Bool) {
        guard link.requestStop(id: id) else { return }
        traceDictation(playbackFailed ? "playback_failed" : "playback_finished", id: id)
        let option = settings.shortcut
        let endpoint = endpoint
        let target = startedTarget
        dictationTask = Task { @MainActor [weak self] in
            let failure: String?
            do {
                guard let target else { throw ProtocolFailure(409, "无法确认本段听写的音频客户端") }
                try Task.checkCancellation()
                let observed = try endpoint.observe()
                if !observed.hasStopped(target.reader) {
                    guard observed.watchReaders == [target.reader] else {
                        throw ProtocolFailure(409, "Codex 的读麦状态已变化，请检查听写")
                    }
                    try endpoint.stop(option, target.pid)
                }
                try await endpoint.waitForStop(target.reader)
                failure = nil
            } catch { failure = error.localizedDescription }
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
                self.link.didStop(id: id, error: issue, confirmed: issue == nil)
                self.publish(nil)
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
            publish(nil)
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
                guard managed, !prepared, !mode.pending else { return }
                guard let live else { throw ProtocolFailure(503, "请检查实时输出配置") }
                guard !busy else { throw ProtocolFailure(409, "请先停止录音并等待尾音") }
                if configuredInputUID != nil { _ = try InputDevices.virtual(live.deviceUID, scope: kAudioObjectPropertyScopeOutput) }
                try validateInput()
                let timingID = UUID().uuidString
                try prepareInput(id: timingID)
                manualPrepared = true
                feedback = ""
                traceDictation("manual_input_mode_ready", id: timingID, operationStarted: requested)
            } catch { feedback = error.localizedDescription }
            publish(nil)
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
    func exitMode(completion: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            defer { completion?() }
            guard !busy else { feedback = "请先停止录音并等待尾音"; publish(nil); return }
            manualPrepared = false
            do {
                try mode.restore()
                inputSessionID = nil
                if automatic { try link.arm() }
                startedTarget = nil
                feedback = ""
            } catch { feedback = "恢复原麦克风失败：\(error.localizedDescription)" }
            publish(nil)
        }
    }
    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.store.expire { self.bluetooth.timedOut(id: $0) }
                self.publish(nil)
            }
            self.timer = timer; timer.resume()
            if managed {
                observeInputChanges()
                if let live {
                    outputDeviceObserver = OutputDeviceObserver(uid: live.deviceUID, queue: queue) { [weak self] online in
                        self?.audioDevicesChanged(outputOnline: online)
                    }
                }
                bluetooth.start(server: self, queue: queue, token: token)
            }
            do {
                let parameters = NWParameters.tcp
                let listener: NWListener
                if host.hasSuffix(".local") {
                    parameters.requiredInterfaceType = .wifi
                    listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
                } else {
                    // Preserve explicit IP bindings, including loopback-only tests.
                    parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
                    listener = try NWListener(using: parameters)
                }
                self.listener = listener
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    if case .ready = state { self.listening = true } else { self.listening = false }
                    switch state {
                    case .ready: self.publish("正在监听 \(self.host):\(self.port) · HTTP测试版")
                    case .failed(let error): self.publish("监听失败：\(error.localizedDescription)")
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                listener.start(queue: queue)
            } catch { publish("服务失败：\(error.localizedDescription)") }
        }
    }

    private func observeInputChanges() {
        var property = InputDevices.address(kAudioHardwarePropertyDefaultInputDevice)
        let callback: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.timer != nil else { return }
            self.publish(nil)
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
        publish(nil)
    }
    func interruptForSleep() {
        queue.async { [self] in
            guard store.isReceiving else { return }
            store.interruptActive(reason: "Mac 即将睡眠，录音未完成")
            publish("Mac 即将睡眠，正在收尾")
        }
    }
    func stop() {
        queue.async { [self] in
            dictationTask?.cancel()
            bluetooth.stop()
            outputDeviceObserver = nil
            if let inputChangeListener {
                var property = InputDevices.address(kAudioHardwarePropertyDefaultInputDevice)
                AudioObjectRemovePropertyListenerBlock(InputDevices.system, &property, queue, inputChangeListener)
                self.inputChangeListener = nil
            }
            timer?.cancel(); timer = nil; listener?.cancel(); listener = nil
            for id in Array(connections.keys) { close(id) }
            store.expire(all: true); publish("服务已停止")
        }
    }
    // The upper label owns mode feedback; the lower label retains receiver events only.
    static func receiverEvent(_ message: String?, managed: Bool, link: DictationLink) -> String {
        if managed || link.state == .disabled { return message ?? "" }
        return [message, link.detail].compactMap { $0 }.joined(separator: " · ")
    }
    @discardableResult private func publish(_ message: String?) -> [PlaybackSnapshot] {
        store.checkArchive()
        let playback = live?.snapshots ?? []
        for item in playback where item.state == "failed" { store.fail(id: item.sessionID, reason: item.error ?? "实时输出失败"); failDictation(id: item.sessionID) }
        if saveDiagnostics { playbackStatus.submit(playback) }
        let sessions = store.snapshots
        for item in sessions where item.state == "failed" { failDictation(id: item.sessionID) }
        for item in playback where item.state == "drained" || item.state == "failed" {
            stopDictation(id: item.sessionID, playbackFailed: item.state == "failed")
        }
        bluetooth.poll(sessions: sessions, playback: playback, link: link)
        applySettingsIfIdle(playback: playback)
        updateReceiveActivity(active: timer != nil && isBusy(playback: playback))
        if !dictationFailures.isEmpty {
            let retained = Set(sessions.map(\.sessionID))
            dictationFailures = dictationFailures.filter { retained.contains($0.key) }
        }
        let control = ["state": link.state.rawValue, "sessionID": link.sessionID ?? "", "detail": link.detail]
        if saveDiagnostics { dictationStatus.submit(control) }
        let playbackByID = Dictionary(uniqueKeysWithValues: playback.map { ($0.sessionID, $0) })
        let bluetoothByID = bluetooth.metricsBySession
        let recordings = sessions.map { session in
            ReceiverRecording(session: session, playback: playbackByID[session.sessionID], bluetooth: bluetoothByID[session.sessionID])
        }
        var snapshot = ReceiverSnapshot(message: Self.receiverEvent(message, managed: managed, link: link), recordings: recordings)
        if managed {
            let current = try? mode.currentInput()
            if let current, current != mode.target, manualPrepared,
               link.state != .uncertain, !isBusy(playback: playback) {
                do {
                    if try mode.relinquishIfInputChanged() {
                        manualPrepared = false
                        feedback = "已保留当前麦克风。要继续用手表，请重新开启手表收音模式。"
                    }
                } catch { feedback = error.localizedDescription }
            }
            let uid = current ?? "未知"
            let state = !prepared && link.state != .uncertain ? "手表收音模式已关闭"
                : automatic ? link.detail : "手表收音模式已开启"
            snapshot.route = [feedback, listening ? "Wi-Fi 在线" : "Wi-Fi 离线", bluetooth.message, "输入 " + uid, state]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            snapshot.prepared = prepared
            snapshot.pending = mode.pending
            snapshot.needsRecovery = needsInputRecovery
            snapshot.online = timer != nil
            snapshot.inputUID = uid
            snapshot.linkState = link.state
            snapshot.feedback = feedback
            snapshot.busy = isBusy(playback: playback)
            snapshot.automatic = automatic
        }
        update(snapshot)
        return playback
    }
    private func accept(_ connection: NWConnection) {
        guard connections.count < 16 else { connection.cancel(); return }
        let id = UUID()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.close(id) }
        timer.resume()
        connections[id] = Connection(network: connection, timeout: timer)
        connection.start(queue: queue)
        nextRequest(id)
    }
    private func close(_ id: UUID) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.timeout.cancel()
        connection.network.cancel()
    }
    private func nextRequest(_ id: UUID) {
        guard let connection = connections[id] else { return }
        connection.timeout.schedule(deadline: .now() + .seconds(CaptureLimits.httpReceiveSeconds))
        receive(connection.network, id: id, parser: HTTPRequestParser())
    }
    private func receive(_ connection: NWConnection, id: UUID, parser: HTTPRequestParser) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            var parser = parser
            do {
                if let data, let request = try parser.append(data) {
                    let response = try self.route(request)
                    let closeRequested = request.headers["connection"]?.split(separator: ",").contains {
                        $0.trimmingCharacters(in: .whitespaces).lowercased() == "close"
                    } ?? false
                    // Health probes and errors stay one-shot. Authenticated POSTs can reuse the connection.
                    let keepAlive = request.method == "POST" && !closeRequested && !complete && error == nil
                    self.respond(connection, id: id, status: 200, body: response, keepAlive: keepAlive)
                    return
                }
                if complete || error != nil { self.close(id); return }
                self.receive(connection, id: id, parser: parser)
            } catch let failure as ProtocolFailure {
                self.respond(connection, id: id, status: failure.status, body: self.jsonError(failure.message))
            } catch {
                self.store.expire(all: true)
                self.respond(connection, id: id, status: 500, body: self.jsonError("接收或磁盘操作失败"))
                self.publish("接收失败：\(error.localizedDescription)")
            }
        }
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
        let parts = r.path.split(separator: "/").map(String.init)
        let decoder = JSONDecoder()
        if parts == ["v1", "sessions"] {
            guard let key = r.headers["idempotency-key"], let spec = try? decoder.decode(AudioSpec.self, from: r.body) else { throw ProtocolFailure(400, "会话参数无效") }
            let result = try createSession(key: key, spec: spec)
            return try encoder.encode(result)
        }
        if parts == ["v1", "sessions", "abort"], r.body.isEmpty, let key = r.headers["idempotency-key"] {
            try store.abort(creationKey: key)
            publish(nil)
            return Data("{}".utf8)
        }
        guard parts.count >= 4, parts[0] == "v1", parts[1] == "sessions", UUID(uuidString: parts[2]) != nil else { throw ProtocolFailure(404, "路径不存在") }
        if parts.count == 5, parts[3] == "chunks", let sequence = Int(parts[4]),
           let start = Int(r.headers["x-start-frame"] ?? ""), let frames = Int(r.headers["x-frame-count"] ?? "") {
            let result = try store.append(id: parts[2], sequence: sequence, start: start, frames: frames, body: r.body, queueFrames: Int(r.headers["x-queue-frames"] ?? "0") ?? -1)
            publish("正在接收音频")
            return try encoder.encode(result)
        }
        if parts.count == 4, parts[3] == "stop", let stop = try? decoder.decode(StopRequest.self, from: r.body) {
            let id = parts[2]
            let waitsForPlayback = r.headers["x-wait-for-playback"] == "1"
            let result = try store.stop(id: id, request: stop, allowPendingArchive: waitsForPlayback)
            link.uploaded(id: id)
            let playback = publish("接收完成")
            if waitsForPlayback, live != nil {
                let output = playback.first { $0.sessionID == id }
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
        guard link.state != .uncertain else { throw ProtocolFailure(409, link.detail) }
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

    func uploadedBLE(id: String) { link.uploaded(id: id) }

    func failedBLE(id: String) { failDictation(id: id) }

    private func createSession(key: String, spec: AudioSpec, bluetooth: Bool = false) throws -> SessionCreated {
        let existing = store.snapshot(createdWith: key)
        if existing == nil, managed {
            guard prepared else { throw ProtocolFailure(409, "请先在 Mac 进入手表收音模式") }
            if manualPrepared {
                try mode.requireTargetInput(message: "Mac 输入已改选，请退出后重新进入手表收音模式")
            }
            if automatic {
                guard link.state != .uncertain, !mode.pending || manualPrepared else {
                    throw ProtocolFailure(409, "请等待上一段结束，或在 AuMic 处理待恢复的输入")
                }
                guard !busy else { throw ProtocolFailure(409, "请等待上一段结束") }
                guard endpoint.trusted() else {
                    feedback = "请在 AuMic 设置中授权发送听写快捷键"
                    publish(nil)
                    throw ProtocolFailure(403, feedback)
                }
                guard live != nil else { throw ProtocolFailure(503, "请检查虚拟音频输出") }
                try validateInput()
            }
        }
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
                publish(nil)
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
        publish("会话已创建，等待音频")
        if let failed = store.snapshot(createdWith: key), failed.state == "failed" {
            throw ProtocolFailure(503, failed.error ?? "音频输出未就绪")
        }
        if automatic && !bluetooth {
            do { try startDictation(id: result.sessionID) }
            catch { store.fail(id: result.sessionID, reason: error.localizedDescription); publish(nil); throw error }
        }
        return result
    }

    private func jsonError(_ message: String) -> Data { (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data() }
    private func respond(_ connection: NWConnection, id: UUID, status: Int, body: Data, keepAlive: Bool = false) {
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\nCache-Control: no-store\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { [weak self] error in
            if keepAlive, error == nil { self?.nextRequest(id) }
            else { self?.close(id) }
        })
    }
}
