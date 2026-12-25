import SwiftUI
import Combine
import AVFoundation
import OSLog
import Synchronization
import WatchKit
#if canImport(AuMicCore)
import AuMicCore
#endif

@MainActor final class RecorderModel: ObservableObject {
    private final class FirstTap: Sendable {
        let seen = Atomic<Bool>(false)
    }
    typealias State = RecordingLifecycle.Phase
    @Published private(set) var state: State = .idle
    @Published private(set) var returnLabel = "↵ 回车"
    @Published private(set) var sendingReturn = false
    @Published private(set) var macMode: UInt8?
    @Published private(set) var modeFailed = false
    @Published private(set) var commandNote = ""
    @Published private(set) var activeChoice: WatchChoice?
    @Published private(set) var choices: [WatchChoice] = []
    @Published private(set) var more: String?
    private var firstPage: WatchPage?
    private func applyPage(_ page: WatchPage?) {
        if firstPage != page {
            choices = page?.items ?? []
            more = page?.next
            firstPage = page
        }
        activeChoice = page?.active
    }
    func choose(_ token: String, bluetooth useBLE: Bool) {
        guard !busy, !sendingReturn, let mode = macMode, mode != 0,
              let key = Data(base64Encoded: LocalConfig.returnKey) else { return }
        let id = UUID()
        keyID = id
        sendingReturn = true
        commandNote = ""
        keyTask = Task {
            defer { if keyID == id { sendingReturn = false; keyTask = nil } }
            let page: WatchPage?
            if useBLE {
                let sender = await bluetoothStandby?.task.value
                guard keyID == id, !Task.isCancelled else { return }
                do {
                    page = try await (bluetooth ?? sender)?.profile(key: key, token: token, until: .now.advanced(by: .seconds(2)))
                } catch {
                    page = nil
                    await refreshBluetoothStandby()
                }
            } else {
                page = try? await makeTransport().profile(key: key, token: token)
            }
            guard keyID == id, !Task.isCancelled else { return }
            guard let page else { commandNote = "未确认，请检查 Mac"; return }
            if token == more {
                choices += page.items.filter { !choices.contains($0) }
                more = page.next
            } else {
                applyPage(page)
                commandNote = page.active?.id == token ? "已切换" : "未确认"
            }
        }
    }
    var targetName: String {
        if let activeChoice { return activeChoice.name }
        return switch macMode.flatMap(ReturnChannel.Action.init(rawValue:)) {
        case .codex: "Codex"
        case .chatterfly: "Chatterfly"
        case .manual: "替代 Mac 麦克风"
        default: "未连接"
        }
    }
    func updateMacMode(bluetooth useBLE: Bool) async {
        guard !busy, !sendingReturn else { return }
        let result: Data?
        if useBLE {
            prepareBluetoothStandbyIfIdle()
            guard case .current(let mode) = await readStandbyMode(allowReplacement: true) else { return }
            result = mode
        } else {
            result = try? await makeTransport().idleMode()
        }
        guard !Task.isCancelled, !busy, !sendingReturn else { return }
        if let result, result.count > 1, let key = Data(base64Encoded: LocalConfig.returnKey),
           let page = try? ReturnChannel(key)?.openPage(Data(result.dropFirst()), binding: Data(result.prefix(1))) {
            applyPage(page)
        } else { applyPage(nil) }
        macMode = result?.first
        modeFailed = macMode == nil
    }
    private enum StandbyRead {
        case current(Data?), superseded
    }

    private func readStandbyMode(allowReplacement: Bool) async -> StandbyRead {
        guard let standby = bluetoothStandby else { return .current(nil) }
        func stillIdle() -> Bool {
            !Task.isCancelled && !busy && !sendingReturn && bluetoothStandbyCanConnect &&
                standby.id == bluetoothStandby?.id
        }
        let sender = await standby.task.value
        guard stillIdle() else { return .superseded }
        guard let sender else { return .current(nil) }
        let mode = try? await sender.idleMode()
        guard stillIdle() else { return .superseded }
        let slow = await sender.slowStandby
        guard stillIdle() else { return .superseded }
        guard slow && allowReplacement else { return .current(mode) }

        // Publish the replacement task before yielding. A concurrent tap takes
        // that same task; the abandoned read must never cancel its new owner.
        trace("ble_slow_standby_replacing")
        bluetoothStandby = nil
        prepareBluetoothStandbyIfIdle(replacing: sender)
        return await readStandbyMode(allowReplacement: false)
    }

    func retryMode(bluetooth useBLE: Bool) async {
        guard !busy else { return }
        resetTransportStatus()
        if useBLE { await refreshBluetoothStandby() }
        await updateMacMode(bluetooth: useBLE)
    }
    private var keyTask: Task<Void, Never>?
    private var keyID = UUID()

    func pressReturn(bluetooth useBLE: Bool, action: ReturnChannel.Action = .enter) {
        guard !busy, !sendingReturn, macMode != nil, macMode != 0, let key = Data(base64Encoded: LocalConfig.returnKey) else { return }
        let id = UUID()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        keyID = id
        sendingReturn = true
        returnLabel = "处理中…"
        commandNote = ""
        keyTask = Task {
            let ok: Bool
            do {
                if useBLE {
                    let sender: BLEAudioSender?
                    if let bluetooth { sender = bluetooth }
                    else { sender = await bluetoothStandby?.task.value }
                    guard keyID == id, !Task.isCancelled else { return }
                    ok = try await sender?.pressReturn(key: key, action: action, until: deadline) == true
                } else {
                    ok = try await makeTransport().pressReturn(key: key, action: action)
                }
            } catch {
                ok = false
                if useBLE { await refreshBluetoothStandby() }
            }
            guard keyID == id else { return }
            if action != .enter {
                if ok { macMode = action.rawValue; activeChoice = nil; firstPage = nil }
                commandNote = ok ? "已切换" : "切换未确认，请看 Mac"
            }
            returnLabel = ok ? "已按回车" : "未确认"
            WKInterfaceDevice.current().play(ok ? (action == .enter ? .success : .click) : .failure)
            try? await Task.sleep(for: .milliseconds(950))
            guard keyID == id else { return }
            sendingReturn = false
            returnLabel = "↵ 回车"
            keyTask = nil
        }
    }

    private func resetReturn() {
        keyID = UUID()
        keyTask?.cancel()
        keyTask = nil
        sendingReturn = false
        commandNote = ""
        returnLabel = "↵ 回车"
    }
    @Published var message = "通过 Wi-Fi 连接 Mac"
    private(set) var waveform = WaveformHistory()
    @Published var seconds: Double = 0
    @Published var received = 0
    @Published private(set) var bleReceivedFrames: Int?
    @Published var queuedSeconds: Double = 0
    @Published var rtt: Double = 0
    @Published var firstAckMS: Double?
    @Published var queueHighWater: Double = 0
    @Published var peakDB: Double = -120
    @Published private(set) var readyToSpeak = false
    @Published var probeBusy = false
    @Published var localOnly = false
    @Published var batchMS = 500
    private var startRequested = Date()
    private var engine: AVAudioEngine?
    private var inputFormat: AVAudioFormat?
    private var continuation: AsyncThrowingStream<AVReadOnlyAudioPCMBuffer, Error>.Continuation?
    private var worker: Task<Void, Never>?
    private var transport: WatchTransport?
    private var bluetooth: BLEAudioSender?
    private var bluetoothStandby: (id: UUID, task: Task<BLEAudioSender?, Never>)?
    private var bluetoothStandbyMonitor: Task<Void, Never>?
    private var bluetoothStandbyEnabled = false
    private var bluetoothStandbyCanConnect = false
    private var observers: [NSObjectProtocol] = []
    @Published private var lifecycle = RecordingLifecycle()
    private var watchdog: Task<Void, Never>?
    private var finishDeadline: (stoppedAt: ContinuousClock.Instant, time: ContinuousClock.Instant, watchdog: Task<Void, Never>)?
    private var bleDiagnostics: [String: String] = [:]
    private var lastPacket = ContinuousClock.now
    private var sceneName = "unknown"
    private var loggedFirstPCM = false
    private var diagnosticSequence: UInt64 = 0
    private let diagnosticOrigin = ContinuousClock.now
    private let log = Logger(subsystem: "com.harry.watchmic.AuMic", category: "recording")
    var captureInProgress: Bool { [.connecting, .recording, .finishing].contains(state) }
    var busy: Bool { captureInProgress || lifecycle.isActivatingAudio || probeBusy }
    init() {
        for name in [AVAudioSession.routeChangeNotification, Notification.Name.AVAudioEngineConfigurationChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.audioConfigurationChanged() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.didBecomeInactiveNotification,
                                                                 object: nil, queue: .main) { [weak self] notification in
            let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            guard context?.source == .system else { return }
            let run = MainActor.assumeIsolated { self?.lifecycle.run }
            guard let run else { return }
            // Tear down outside the audio session notification. A later run owns its own engine.
            Task { @MainActor [weak self] in
                guard let self, self.lifecycle.isCurrent(run), self.lifecycle.canInterruptInput else { return }
                self.trace("audio_interruption_began", run: run)
                self.fail(ProtocolFailure(500, "音频会话中断，请重新开始"))
            }
        })
    }
    private func audioConfigurationChanged() {
        // Category/route notifications caused by setCategory/activate are normal.
        // Only a running capture with changed format/stopped engine is invalidated.
        guard state == .recording, let engine, let expected = inputFormat else { return }
        let actual = engine.inputNode.outputFormat(forBus: 0)
        if CaptureConfiguration.requiresRestart(isRunning: engine.isRunning,
            expectedRate: expected.sampleRate, expectedChannels: expected.channelCount,
            actualRate: actual.sampleRate, actualChannels: actual.channelCount) {
            fail(ProtocolFailure(500, "音频输入已变化，请重新开始"))
        } else { log.info("Ignored unchanged startup/route notification") }
    }
    func sceneChanged(_ phase: ScenePhase) {
        switch phase {
        case .active: sceneName = "active"
        case .inactive: sceneName = "inactive"
        case .background: sceneName = "background"
        @unknown default: sceneName = "unknown"
        }
        if phase != .active && sendingReturn {
            resetReturn()
        }
        trace("scene_changed")
    }
    func setBluetoothStandby(enabled: Bool, phase: ScenePhase) {
        // A dimmed watch may still have AuMic in the foreground. Keep the existing
        // link then, but only scan for a replacement while the app is interactive.
        bluetoothStandbyEnabled = enabled && phase != .background && !CommandLine.arguments.contains("--ble-connect-on-demand")
        bluetoothStandbyCanConnect = bluetoothStandbyEnabled && phase == .active
        if bluetoothStandbyCanConnect {
            prepareBluetoothStandbyIfIdle()
            guard bluetoothStandbyMonitor == nil else { return }
            bluetoothStandbyMonitor = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard let self else { return }
                    await self.refreshBluetoothStandby()
                }
            }
        } else {
            bluetoothStandbyMonitor?.cancel()
            bluetoothStandbyMonitor = nil
        }
        if !bluetoothStandbyEnabled {
            let standby = bluetoothStandby?.task
            bluetoothStandby = nil
            if enabled && !busy { macMode = nil }
            standby?.cancel()
            if let standby { Task { await standby.value?.cancel() } }
        }
    }
    private func refreshBluetoothStandby() async {
        guard bluetoothStandbyCanConnect, !busy, !lifecycle.isCleaning(.bluetooth) else { return }
        if let standby = bluetoothStandby {
            let sender = await standby.task.value
            let connected = await sender?.hasSubscribedLink == true
            guard !connected, !Task.isCancelled, bluetoothStandbyCanConnect, !busy,
                  bluetoothStandby?.id == standby.id else { return }
            bluetoothStandby = nil
            macMode = nil
            await sender?.cancel()
        }
        guard !Task.isCancelled else { return }
        prepareBluetoothStandbyIfIdle()
    }
    private func prepareBluetoothStandbyIfIdle(reusing connectedSender: BLEAudioSender? = nil,
                                               replacing staleSender: BLEAudioSender? = nil) {
        guard bluetoothStandbyEnabled, bluetoothStandbyCanConnect || connectedSender != nil,
              !busy, bluetoothStandby == nil, !lifecycle.isCleaning(.bluetooth) else { return }
        let task = Task<BLEAudioSender?, Never> {
            if let connectedSender { return connectedSender }
            if let staleSender { await staleSender.cancel() }
            guard !Task.isCancelled else { return nil }
            let sender = await BLEAudioSender()
            do {
                try await sender.prepareStandby()
                try Task.checkCancellation()
                return sender
            } catch {
                await sender.cancel()
                return nil
            }
        }
        bluetoothStandby = (UUID(), task)
    }
    private func trace(_ event: String, run: UUID? = nil, details: [String: String] = [:]) {
        #if DEBUG
        diagnosticSequence += 1
        let elapsed = BLEAudioWire.milliseconds(diagnosticOrigin.duration(to: .now))
        let entry = RecordingDiagnostics.Entry(time: Date(), monotonicSeconds: Double(elapsed) / 1000,
            sequence: diagnosticSequence, event: event,
            runID: (run ?? lifecycle.run)?.uuidString, state: state.rawValue,
            capturedSeconds: seconds, scene: sceneName, details: details.merging([
                "watchBuild": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
            ]) { current, _ in current })
        Task { await RecordingDiagnostics.shared.append(entry) }
        #endif
    }
    @discardableResult private func move(to next: State, run: UUID) -> Bool {
        guard lifecycle.move(to: next, run: run) else { return false }
        state = lifecycle.phase; trace("phase_changed", run: run); log.info("Capture phase: \(next.rawValue, privacy: .public)"); return true
    }
    private func makeTransport(run: UUID? = nil) throws -> WatchTransport {
        guard let url = URL(string: LocalConfig.address), url.scheme == "http", url.host != nil, !LocalConfig.token.isEmpty else { throw ProtocolFailure(400, "请先在Mac运行启动入口生成配置") }
        let fallback = LocalConfig.fallbackAddress.flatMap { URL(string: $0) }
        return WatchTransport(base: url, token: LocalConfig.token, fallback: fallback) { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, let run, self.lifecycle.isCurrent(run) else { return }
                if self.firstAckMS == nil {
                    self.firstAckMS = Date().timeIntervalSince(self.startRequested) * 1000
                    self.trace("first_transport_ack", run: run)
                }
                self.queueHighWater = Double(progress.highWater) / 16000
                self.received = progress.ack + 1; self.queuedSeconds = Double(progress.queuedFrames) / 16000; self.rtt = progress.rttMS
            }
        }
    }
    #if DEBUG
    func observeExistingBluetoothLink() async {
        guard !busy else { return }
        probeBusy = true
        defer { probeBusy = false }
        trace("ble_observe_started")
        let sender = await BLEAudioSender()
        do {
            let result = try await sender.observeExistingAudioLink()
            trace("ble_observe_finished", details: ["samples": String(result.samples), "matches": String(result.matches)])
        } catch {
            trace("ble_observe_failed", details: ["error": describe(error)])
        }
    }

    /// Developer launch probe. Discovers and subscribes without beginning a recording or sending a draft.
    func probeBluetoothLink() async {
        guard !busy else { return }
        probeBusy = true
        let sender = await BLEAudioSender()
        trace("ble_probe_started")
        do {
            try await sender.prepareStandby()
            trace("ble_probe_connected", details: await sender.diagnostics)
        } catch {
            var diagnostics = await sender.diagnostics
            diagnostics["error"] = describe(error)
            trace("ble_probe_failed", details: diagnostics)
        }
        await sender.cancel()
        probeBusy = false
    }
    #endif
    func probe() {
        guard !busy else { return }
        bleReceivedFrames = nil
        probeBusy = true; message = "测试连接中…"
        Task {
            var client: WatchTransport?
            do {
                client = try makeTransport(); let ms = try await client!.health()
                message = String(format: "连接成功 · RTT %.0fms", ms)
            } catch { message = describe(error) }
            await client?.cancel(); probeBusy = false
        }
    }
    func resetTransportStatus() {
        guard !busy else { return }
        macMode = nil; modeFailed = false
        lifecycle.cancel()
        state = lifecycle.phase
        resetReturn()
        resetCaptureMetrics()
        message = "通过 Wi-Fi 连接 Mac"
    }

    private func resetCaptureMetrics() {
        bleReceivedFrames = nil
        seconds = 0; received = 0; waveform = WaveformHistory(); queuedSeconds = 0; rtt = 0; peakDB = -120
        firstAckMS = nil; queueHighWater = 0
        readyToSpeak = false
    }

    private func connectBluetooth(run: UUID, until deadline: ContinuousClock.Instant) async throws -> BLEAudioSender {
        let standby = bluetoothStandby?.task
        bluetoothStandby = nil
        let prepared = await withTaskCancellationHandler {
            await standby?.value
        } onCancel: {
            standby?.cancel()
        }
        let sender: BLEAudioSender
        if let prepared { sender = prepared }
        else { sender = await BLEAudioSender() }
        guard lifecycle.isCurrent(run), !Task.isCancelled else {
            await sender.cancel()
            throw CancellationError()
        }
        bluetooth = sender
        try await sender.connect(until: deadline)
        let details = await sender.diagnostics
        try Task.checkCancellation()
        guard lifecycle.isCurrent(run) else { throw CancellationError() }
        trace("transport_ready", run: run, details: details)
        return sender
    }

    private func activateAudio(run: UUID) async throws {
        guard lifecycle.beginAudioActivation(run: run) else { throw CancellationError() }
        defer {
            if lifecycle.endAudioActivation(run: run) { deactivateAudio() }
        }
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.record, mode: .default, options: [])
        // Haptics are optional. Unsupported settings must not prevent capture.
        try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
        guard try await audio.activate(options: []) else { throw ProtocolFailure(500, "音频会话未激活") }
    }

    private func deactivateAudio() {
        guard !lifecycle.isActivatingAudio else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func start(useBluetooth: Bool = false) {
        let onlyLocal = localOnly && !useBluetooth
        let route: RecordingLifecycle.Transport? = onlyLocal ? nil : (useBluetooth ? .bluetooth : .wifi)
        guard !busy else { return }
        guard let run = lifecycle.begin(transport: route) else {
            if let route, lifecycle.isCleaning(route) {
                message = useBluetooth ? "蓝牙正在恢复，可切换 Wi-Fi 或稍后再试。" : "Wi-Fi 连接正在恢复，可切换蓝牙或稍后再试。"
            }
            return
        }
        // Acknowledge acceptance before touching the audio session. Speech readiness
        // still depends on captured audio and transport confirmation.
        WKInterfaceDevice.current().play(.start)
        state = lifecycle.phase
        resetReturn()
        resetCaptureMetrics()
        loggedFirstPCM = false
        bleDiagnostics = [:]
        bleReceivedFrames = useBluetooth ? 0 : nil
        message = "正在连接，请稍候再讲话"
        let milliseconds = batchMS
        #if DEBUG
        let earlyCapture = !onlyLocal && !useBluetooth && CommandLine.arguments.contains("--d-early-capture")
        let serialBluetooth = useBluetooth && !earlyCapture && CommandLine.arguments.contains("--ble-serial-audio-setup")
        #else
        let earlyCapture = false
        let serialBluetooth = false
        #endif
        var startDetails = ["transport": useBluetooth ? "ble" : onlyLocal ? "local" : "wifi"]
        if earlyCapture { startDetails["earlyCapture"] = "true" }
        if useBluetooth { startDetails["audioSetup"] = serialBluetooth ? "serial" : "parallel" }
        if !useBluetooth && !onlyLocal { startDetails["batchMS"] = String(milliseconds) }
        trace("start_pressed", run: run, details: startDetails)
        startRequested = Date()
        worker = Task { [self] in
            do {
                let granted = await AVAudioApplication.requestRecordPermission()
                guard lifecycle.isCurrent(run) else { return }
                guard granted else { throw ProtocolFailure(403, "未允许麦克风权限，请在手表设置中允许AuMic使用麦克风") }
                let connectionDeadline = ContinuousClock.now.advanced(by: .seconds(CaptureLimits.bluetoothHandshakeSeconds))
                if useBluetooth { message = "正在查找 Mac 蓝牙接收端…" }
                async let connectedBluetooth = useBluetooth ? connectBluetooth(run: run, until: connectionDeadline) : nil
                if serialBluetooth {
                    _ = try await connectedBluetooth
                    guard lifecycle.isCurrent(run) else { return }
                }
                let client = onlyLocal || useBluetooth ? nil : try makeTransport(run: run)
                transport = client
                // The health check is read-only. Create the receiver session only after
                // both the microphone session and the selected receiver are ready.
                async let health = client?.health()
                trace("audio_session_activating", run: run)
                try await activateAudio(run: run)
                guard lifecycle.isCurrent(run) else { return }
                trace("audio_session_active", run: run)
                let earlyStream: AsyncThrowingStream<AVReadOnlyAudioPCMBuffer, Error>?
                if earlyCapture {
                    earlyStream = try beginCapture(earlyRun: run)
                    guard move(to: .recording, run: run) else { return }
                    message = "麦克风已启动，正在连接 Mac"
                } else {
                    earlyStream = nil
                }
                let ble = try await connectedBluetooth
                var receiverSessionID: String?
                if let client {
                    _ = try await health
                    guard lifecycle.isCurrent(run) else { await client.cancel(); return }
                    receiverSessionID = try await client.create()
                }
                guard lifecycle.isCurrent(run) else { await client?.cancel(); return }
                if client != nil { trace("transport_ready", run: run) }
                let stream = try earlyStream ?? beginCapture()
                let converter = PCMConverter()
                var chunker = PCMChunker(milliseconds: milliseconds)
                if !earlyCapture {
                    guard move(to: .recording, run: run) else { return }
                    message = useBluetooth ? "正在等待 Mac 确认蓝牙音频…" : "正在启动麦克风，请稍候"
                }
                if state == .recording { startWatchdog(run: run) }
                #if DEBUG
                var nextBLEProgressSample = ContinuousClock.now
                #endif
                var bleReadyForSpeech = false
                for try await buffer in stream {
                    try Task.checkCancellation()
                    guard lifecycle.isCurrent(run) else { return }
                    lastPacket = .now
                    let (data, db) = try await converter.convertCapture(buffer)
                    try Task.checkCancellation()
                    guard lifecycle.isCurrent(run) else { return }
                    seconds += Double(data.count / 2) / 16000
                    if !loggedFirstPCM, !data.isEmpty {
                        loggedFirstPCM = true; trace("first_pcm", run: run)
                    }
                    // Keep all startup PCM. Signal readiness only after actual converted input
                    // has accumulated 200ms, rather than immediately after engine.start().
                    let audioConfirmed = onlyLocal || (useBluetooth ? bleReadyForSpeech : received > 0)
                    if !readyToSpeak, seconds >= 0.2, state == .recording, audioConfirmed {
                        readyToSpeak = true
                        if useBluetooth { message = "可以讲话 · 蓝牙直连 Mac" }
                        else { message = onlyLocal ? "可以讲话 · 满10秒自动结束" : "可以讲话 · 正在传送到Mac" }
                        trace("ready_for_speech", run: run)
                        log.info("Ready for speech: capturedFrames=\(Int(self.seconds * 16000))")
                    }
                    if db > peakDB { peakDB = db }
                    let now = ContinuousClock.now
                    waveform.add(Float(max(0, min(1, (db + 65) / 65))), at: now)
                    if let ble {
                        let status = try await ble.enqueue(data, stoppedAt: finishDeadline?.stoppedAt)
                        guard lifecycle.isCurrent(run) else { return }
                        if bleReceivedFrames == 0, status.receivedFrames > 0 {
                            trace("first_transport_ack", run: run)
                        }
                        bleReceivedFrames = status.receivedFrames
                        bleReadyForSpeech = status.readyForSpeech
                        queuedSeconds = Double(status.queuedFrames) / 16000
                        bleDiagnostics = status.diagnostics
                        #if DEBUG
                        if now >= nextBLEProgressSample {
                            trace("ble_progress_sample", run: run, details: status.diagnostics)
                            nextBLEProgressSample = now.advanced(by: .seconds(1))
                        }
                        #endif
                    } else {
                        for chunk in try chunker.append(data) { try await client?.enqueue(chunk) }
                    }
                    try await client?.check()
                    try Task.checkCancellation()
                    guard lifecycle.isCurrent(run) else { return }
                    if onlyLocal && seconds >= 10 && state == .recording { beginFinishing(run: run) }
                }
                try Task.checkCancellation()
                guard lifecycle.isCurrent(run) else { return }
                beginFinishing(run: run)
                let tail = try await converter.drain()
                try Task.checkCancellation()
                guard lifecycle.isCurrent(run) else { return }
                seconds += Double(tail.count / 2) / 16000
                var reusableBluetooth: BLEAudioSender?
                if let ble {
                    try await ble.enqueue(tail, stoppedAt: finishDeadline?.stoppedAt)
                    let status = try await ble.finish()
                    receiverSessionID = status.receiverSessionID
                    if bluetoothStandbyEnabled, await ble.returnToStandby(), bluetoothStandbyEnabled {
                        reusableBluetooth = ble
                    } else {
                        await ble.cancel()
                    }
                    guard lifecycle.isCurrent(run) else { return }
                    bleReceivedFrames = status.receivedFrames
                    queuedSeconds = 0
                    queueHighWater = Double(status.highWaterFrames) / 16000
                    message = "蓝牙已完成"
                    trace("ble_complete", run: run, details: status.diagnostics.merging(["stopToAckMS": String(status.stopToAckMS)]) { _, latest in latest })
                    bluetooth = nil
                } else {
                    for chunk in try chunker.append(tail, final: true) { try await client?.enqueue(chunk) }
                    try await client?.finish(finalSequence: chunker.finalSequence, totalFrames: chunker.totalFrames,
                                             deadline: finishDeadline?.time)
                }
                try Task.checkCancellation()
                guard lifecycle.isCurrent(run) else { return }
                finishDeadline?.watchdog.cancel(); finishDeadline = nil
                // Deactivate before making the next start available.
                deactivateAudio()
                guard move(to: .idle, run: run) else { return }
                waveform = WaveformHistory()
                if !useBluetooth { message = onlyLocal ? String(format: "本地检查结束 · %.1f秒\n峰值 %.0f dB", seconds, peakDB) : "已完成 · Mac确认全部尾音" }
                log.info("Completed capture: frames=\(chunker.totalFrames), peakDB=\(self.peakDB)")
                var diagnostics = ["peakQueueSeconds": String(queueHighWater)]
                if let receiverSessionID { diagnostics["receiverSessionID"] = receiverSessionID }
                trace("completed", run: run, details: diagnostics)
                transport = nil; worker = nil
                if useBluetooth { prepareBluetoothStandbyIfIdle(reusing: reusableBluetooth) }
            } catch {
                if let bluetooth, lifecycle.isCurrent(run) {
                    let details = await bluetooth.diagnostics
                    if lifecycle.isCurrent(run) { bleDiagnostics = details }
                }
                if let client = transport, lifecycle.isCurrent(run) {
                    let details = await client.uploadDiagnostics
                    if lifecycle.isCurrent(run) { trace("wifi_upload_failed", run: run, details: details) }
                }
                if lifecycle.isCurrent(run) { fail(error) }
            }
        }
    }
    private func startWatchdog(run: UUID) {
        lastPacket = .now
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.lifecycle.isCurrent(run), self.state == .recording else { return }
                let timeout = CaptureLimits.microphoneIdleSeconds
                if self.lastPacket.duration(to: .now) > .seconds(timeout) {
                    self.fail(ProtocolFailure(500, "超过\(timeout)秒没有麦克风数据，请重新开始"))
                    return
                }
            }
        }
    }
    private func beginCapture(earlyRun: UUID? = nil) throws -> AsyncThrowingStream<AVReadOnlyAudioPCMBuffer, Error> {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { throw ProtocolFailure(500, "麦克风不是可用的Float32输入") }
        let queuedBuffers = earlyRun == nil ? 20 : CaptureLimits.queuedAudioSeconds * 10
        let (stream, continuation) = AsyncThrowingStream<AVReadOnlyAudioPCMBuffer, Error>.makeStream(bufferingPolicy: .bufferingOldest(queuedBuffers))
        self.continuation = continuation; inputFormat = format
        let first = earlyRun.map { _ in FirstTap() }
        try input.installAudioTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * 0.1), format: format) { [weak self] buffer, _ in
            switch continuation.yield(buffer) {
            case .enqueued:
                if let first, let earlyRun, !first.seen.exchange(true, ordering: .relaxed) {
                    Task { @MainActor [weak self] in self?.earlyAudioReady(run: earlyRun) }
                }
            case .dropped:
                let error = ProtocolFailure(503, "采集缓冲已满，请重新开始")
                continuation.finish(throwing: error)
                if let earlyRun {
                    Task { @MainActor [weak self] in
                        guard let self, self.lifecycle.isCurrent(earlyRun) else { return }
                        self.fail(error)
                    }
                }
            case .terminated: break
            @unknown default: break
            }
        }
        self.engine = engine
        engine.prepare(); try engine.start()
        log.info("Input rate=\(format.sampleRate), channels=\(format.channelCount)")
        return stream
    }
    private func earlyAudioReady(run: UUID) {
        guard lifecycle.isCurrent(run), state == .recording, !readyToSpeak else { return }
        readyToSpeak = true
        message = "可以讲话 · 声音已开始采集"
        trace("ready_for_speech", run: run)
    }
    private func beginFinishing(run: UUID) {
        guard lifecycle.isCurrent(run) else { return }
        if state == .recording {
            guard move(to: .finishing, run: run) else { return }
            let stoppedAt = ContinuousClock.now
            let timeout = CaptureLimits.finishingSeconds
            let deadline = stoppedAt.advanced(by: .seconds(timeout))
            readyToSpeak = false
            if bluetooth != nil {
                message = "停止收音 · 等待蓝牙尾音确认…"
            } else {
                message = localOnly ? "正在结束本地检查…" : "停止收音，等待尾音确认…"
            }
            stopCapture()
            WKInterfaceDevice.current().play(.stop)
            finishDeadline = (stoppedAt, deadline, Task { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                guard let self, self.lifecycle.isCurrent(run), self.state == .finishing else { return }
                self.fail(ProtocolFailure(504, "结束处理超过\(timeout)秒，请重新开始"))
            })
        }
    }
    func stopPressChanged(_ pressed: Bool) {
        trace(pressed ? "stop_touch_down" : "stop_touch_up")
        // build7 logs show recognized down/up pairs without a Button action.
        // Stop at the earliest recognized intent, even if release is cancelled.
        // The regular Button action may follow; the phase guard makes it harmless.
        if pressed { stop() }
    }
    func stop() {
        trace("stop_pressed")
        guard let run = lifecycle.run, state == .recording else { trace("stop_ignored"); return }
        trace("stop_accepted", run: run)
        beginFinishing(run: run)
    }
    func cancel() {
        guard state == .connecting || state == .recording || state == .finishing else { return }
        resetReturn()
        trace("cancel_pressed")
        let run = lifecycle.run
        lifecycle.cancel(); state = lifecycle.phase; stopCapture()
        worker?.cancel(); worker = nil; finishDeadline?.watchdog.cancel(); finishDeadline = nil
        abortTransports(run: run)
        deactivateAudio()
        waveform = WaveformHistory(); readyToSpeak = false; message = "已取消采集"
    }
    private func abortTransports(run: UUID?) {
        if let bluetooth {
            self.bluetooth = nil
            cleanUp(.bluetooth, run: run) { await bluetooth.abort() }
        }
        if let transport {
            self.transport = nil
            cleanUp(.wifi, run: run) { await transport.abort() }
        }
    }
    private func cleanUp(_ route: RecordingLifecycle.Transport, run: UUID?,
                         abort: @escaping @Sendable () async -> Void) {
        lifecycle.beginCleanup(route)
        trace("transport_cleanup_started", run: run, details: ["transport": route.rawValue])
        Task { [weak self] in
            await abort()
            guard let self else { return }
            self.lifecycle.endCleanup(route)
            self.trace("transport_cleanup_finished", run: run, details: ["transport": route.rawValue])
            self.prepareBluetoothStandbyIfIdle()
        }
    }
    private func stopCapture() {
        watchdog?.cancel(); watchdog = nil
        // Finish the producer once, before disposing its engine. The consumer drains queued buffers.
        continuation?.finish(); continuation = nil
        if let engine {
            trace("capture_stop_begin")
            let started = Date()
            engine.stop(); engine.inputNode.removeTap(onBus: 0)
            trace("capture_stopped", details: ["stopMilliseconds": String(Date().timeIntervalSince(started) * 1000)])
        }
        engine = nil; inputFormat = nil
    }
    private func fail(_ error: any Error) {
        resetReturn()
        trace("failed", details: bleDiagnostics.merging(["error": describe(error)]) { _, latest in latest })
        let run = lifecycle.run
        lifecycle.fail(); state = lifecycle.phase
        stopCapture(); worker?.cancel(); worker = nil; finishDeadline?.watchdog.cancel(); finishDeadline = nil
        abortTransports(run: run)
        deactivateAudio()
        waveform = WaveformHistory(); readyToSpeak = false; message = describe(error)
        log.error("Capture failed: \(self.message, privacy: .public)")
    }
    private func describe(_ error: any Error) -> String {
        if BLELinkPreparation.isEncryptionTimeout(error) { return "蓝牙加密连接超时" }
        if let failure = error as? ProtocolFailure { return failure.message }
        let ns = error as NSError
        log.error("Error domain=\(ns.domain, privacy: .public) code=\(ns.code)")
        return error.localizedDescription
    }
}
