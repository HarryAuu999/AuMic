import SwiftUI
import Combine
import AVFoundation
import OSLog
import WatchKit
#if canImport(AuMicCore)
import AuMicCore
#endif

@MainActor final class RecorderModel: ObservableObject {
    typealias State = RecordingLifecycle.Phase
    @Published private(set) var state: State = .idle
    @Published var message = "通过 Wi-Fi 连接 Mac"
    @Published var level: Float = 0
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
    private var observers: [NSObjectProtocol] = []
    private var lifecycle = RecordingLifecycle()
    private var watchdog: Task<Void, Never>?
    private var finishDeadline: Task<Void, Never>?
    private var lastPacket = Date()
    private var sceneName = "unknown"
    private var loggedFirstPCM = false
    private var diagnosticSequence: UInt64 = 0
    private let log = Logger(subsystem: "com.harry.watchmic.AuMic", category: "recording")
    var busy: Bool { [.connecting, .recording, .finishing].contains(state) || probeBusy }
    init() {
        for name in [AVAudioSession.didBecomeInactiveNotification, AVAudioSession.routeChangeNotification, Notification.Name.AVAudioEngineConfigurationChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let inactive = notification.name == AVAudioSession.didBecomeInactiveNotification
                Task { @MainActor [weak self] in self?.audioConfigurationChanged(inactive: inactive) }
            })
        }
    }
    private func audioConfigurationChanged(inactive: Bool) {
        // Category/route notifications caused by setCategory/activate are normal.
        // Only a running capture with changed format/stopped engine is invalidated.
        guard state == .recording, let engine, let expected = inputFormat else { return }
        let actual = engine.inputNode.outputFormat(forBus: 0)
        if inactive || CaptureConfiguration.requiresRestart(isRunning: engine.isRunning,
            expectedRate: expected.sampleRate, expectedChannels: expected.channelCount,
            actualRate: actual.sampleRate, actualChannels: actual.channelCount) {
            fail(ProtocolFailure(500, inactive ? "音频会话中断，请重新开始" : "音频输入已变化，请重新开始"))
        } else { log.info("Ignored unchanged startup/route notification") }
    }
    func sceneChanged(_ phase: ScenePhase) {
        switch phase {
        case .active: sceneName = "active"
        case .inactive: sceneName = "inactive"
        case .background: sceneName = "background"
        @unknown default: sceneName = "unknown"
        }
        trace("scene_changed")
    }
    private func trace(_ event: String, run: UUID? = nil, details: [String: String] = [:]) {
        diagnosticSequence += 1
        let entry = RecordingDiagnostics.Entry(time: Date(), sequence: diagnosticSequence, event: event,
            runID: (run ?? lifecycle.run)?.uuidString, state: state.rawValue,
            capturedSeconds: seconds, scene: sceneName, details: details)
        Task { await RecordingDiagnostics.shared.append(entry) }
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
                if self.firstAckMS == nil { self.firstAckMS = Date().timeIntervalSince(self.startRequested) * 1000 }
                self.queueHighWater = Double(progress.highWater) / 16000
                self.received = progress.ack + 1; self.queuedSeconds = Double(progress.queuedFrames) / 16000; self.rtt = progress.rttMS
            }
        }
    }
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
        lifecycle.cancel()
        state = lifecycle.phase
        resetCaptureMetrics()
        message = "通过 Wi-Fi 连接 Mac"
    }

    private func resetCaptureMetrics() {
        bleReceivedFrames = nil
        seconds = 0; received = 0; level = 0; queuedSeconds = 0; rtt = 0; peakDB = -120
        firstAckMS = nil; queueHighWater = 0
        readyToSpeak = false
    }

    func start(useBluetooth: Bool = false) {
        guard !busy, let run = lifecycle.begin() else { return }
        state = lifecycle.phase
        resetCaptureMetrics()
        loggedFirstPCM = false
        bleReceivedFrames = useBluetooth ? 0 : nil
        message = "正在连接，请稍候再讲话"
        trace("start_pressed", run: run, details: ["transport": useBluetooth ? "ble" : localOnly ? "local" : "wifi"])
        startRequested = Date()
        let onlyLocal = localOnly && !useBluetooth
        let milliseconds = batchMS
        worker = Task { [self] in
            do {
                let granted = await AVAudioApplication.requestRecordPermission()
                guard lifecycle.isCurrent(run) else { return }
                guard granted else { throw ProtocolFailure(403, "未允许麦克风权限，请在手表设置中允许AuMic使用麦克风") }
                let ble: BLEAudioSender?
                if useBluetooth {
                    let sender = BLEAudioSender()
                    bluetooth = sender
                    ble = sender
                    message = "正在查找 Mac 蓝牙接收端…"
                    try await sender.connect()
                    guard lifecycle.isCurrent(run) else { return }
                } else {
                    ble = nil
                }
                let audio = AVAudioSession.sharedInstance()
                // Speech capture uses normal system processing; measurement intentionally reduces dynamics processing.
                try audio.setCategory(.record, mode: .default, options: [])
                let activated = try await audio.activate(options: [])
                guard lifecycle.isCurrent(run) else {
                    if lifecycle.run == nil { try? audio.setActive(false) }
                    return
                }
                guard activated else { throw ProtocolFailure(500, "音频会话未激活") }
                let client: WatchTransport?
                if onlyLocal || useBluetooth { client = nil } else {
                    let new = try makeTransport(run: run); transport = new; client = new
                    _ = try await new.health()
                    guard lifecycle.isCurrent(run) else { await new.cancel(); return }
                    try await new.create()
                }
                guard lifecycle.isCurrent(run) else { await client?.cancel(); return }
                let stream = try beginCapture()
                let converter = PCMConverter()
                var chunker = PCMChunker(milliseconds: milliseconds)
                guard move(to: .recording, run: run) else { return }
                message = useBluetooth ? "正在等待 Mac 确认蓝牙音频…" : "正在启动麦克风，请稍候"
                startWatchdog(run: run)
                for try await buffer in stream {
                    try Task.checkCancellation()
                    guard lifecycle.isCurrent(run) else { return }
                    var channels: [[Float]] = []
                    for channel in 0..<Int(buffer.format.channelCount) {
                        guard case .float(let span) = buffer.channelData(channel) else { throw ProtocolFailure(500, "麦克风缓冲格式变化") }
                        var values: [Float] = []; values.reserveCapacity(buffer.frameLength)
                        for index in 0..<buffer.frameLength { values.append(span[index]) }
                        channels.append(values)
                    }
                    let packet = AudioPacket(channels: channels, sampleRate: buffer.format.sampleRate)
                    lastPacket = Date()
                    let data = try await converter.convert(packet)
                    try Task.checkCancellation()
                    guard lifecycle.isCurrent(run) else { return }
                    seconds += Double(data.count / 2) / 16000
                    if !loggedFirstPCM, !data.isEmpty {
                        loggedFirstPCM = true; trace("first_pcm", run: run)
                    }
                    // Keep all startup PCM. Signal readiness only after actual converted input
                    // has accumulated 200ms, rather than immediately after engine.start().
                    if !readyToSpeak, seconds >= 0.2, state == .recording, ble == nil || (ble?.receivedFrames ?? 0) > 0 {
                        readyToSpeak = true
                        if useBluetooth { message = "可以讲话 · 蓝牙直连 Mac" }
                        else { message = onlyLocal ? "可以讲话 · 满10秒自动结束" : "可以讲话 · 正在传送到Mac" }
                        trace("ready_for_speech", run: run)
                        WKInterfaceDevice.current().play(.start)
                        log.info("Ready for speech: capturedFrames=\(Int(self.seconds * 16000))")
                    }
                    let samples = packet.channels[0]
                    let rms = sqrt(samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count))
                    let db = 20 * log10(max(Double(rms), 0.000001))
                    peakDB = max(peakDB, db)
                    // A dB scale makes quiet speech visible without promising intelligibility.
                    level = Float(max(0, min(1, (db + 65) / 65)))
                    if let ble {
                        try ble.enqueue(data)
                        bleReceivedFrames = ble.receivedFrames
                        queuedSeconds = Double(ble.queuedFrames) / 16000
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
                if let ble {
                    try ble.enqueue(tail)
                    try await ble.finish()
                    bleReceivedFrames = ble.receivedFrames
                    queuedSeconds = 0
                    queueHighWater = Double(ble.highWaterFrames) / 16000
                    message = "蓝牙完成 · \(ble.receivedFrames) 帧 · 停录到确认 \(ble.stopToAckMS) ms"
                    trace("ble_complete", run: run, details: ble.diagnostics.merging(["stopToAckMS": String(ble.stopToAckMS)]) { _, latest in latest })
                    ble.cancel()
                    bluetooth = nil
                } else {
                    for chunk in try chunker.append(tail, final: true) { try await client?.enqueue(chunk) }
                    try await client?.finish(finalSequence: chunker.finalSequence, totalFrames: chunker.totalFrames)
                }
                try Task.checkCancellation()
                guard lifecycle.isCurrent(run) else { return }
                finishDeadline?.cancel(); finishDeadline = nil
                // Deactivate before making the next start available.
                try? audio.setActive(false, options: .notifyOthersOnDeactivation)
                guard move(to: .idle, run: run) else { return }
                level = 0
                if !useBluetooth { message = onlyLocal ? String(format: "本地检查结束 · %.1f秒\n峰值 %.0f dB", seconds, peakDB) : "已完成 · Mac确认全部尾音" }
                log.info("Completed capture: frames=\(chunker.totalFrames), peakDB=\(self.peakDB)")
                trace("completed", run: run)
                transport = nil; worker = nil
            } catch { if lifecycle.isCurrent(run) { fail(error) } }
        }
    }
    private func startWatchdog(run: UUID) {
        lastPacket = Date()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.lifecycle.isCurrent(run), self.state == .recording else { return }
                if Date().timeIntervalSince(self.lastPacket) > 3 { self.fail(ProtocolFailure(500, "超过3秒没有麦克风数据，请重新开始")); return }
            }
        }
    }
    private func beginCapture() throws -> AsyncThrowingStream<AVReadOnlyAudioPCMBuffer, Error> {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { throw ProtocolFailure(500, "麦克风不是可用的Float32输入") }
        let (stream, continuation) = AsyncThrowingStream<AVReadOnlyAudioPCMBuffer, Error>.makeStream(bufferingPolicy: .bufferingOldest(6))
        self.continuation = continuation; inputFormat = format
        try input.installAudioTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * 0.1), format: format) { buffer, _ in
            if case .dropped = continuation.yield(buffer) { continuation.finish(throwing: ProtocolFailure(503, "采集处理队列已满，请重新开始")) }
        }
        self.engine = engine
        engine.prepare(); try engine.start()
        log.info("Input rate=\(format.sampleRate), channels=\(format.channelCount)")
        return stream
    }
    private func beginFinishing(run: UUID) {
        guard lifecycle.isCurrent(run) else { return }
        if state == .recording {
            guard move(to: .finishing, run: run) else { return }
            readyToSpeak = false
            if let bluetooth {
                bluetooth.markStopped()
                message = "停止收音 · 等待蓝牙尾音确认…"
            } else {
                message = localOnly ? "正在结束本地检查…" : "停止收音，等待尾音确认…"
            }
            stopCapture()
            finishDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                guard let self, self.lifecycle.isCurrent(run), self.state == .finishing else { return }
                self.fail(ProtocolFailure(504, "结束处理超过8秒，请重新开始"))
            }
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
        trace("cancel_pressed")
        lifecycle.cancel(); state = lifecycle.phase; stopCapture()
        worker?.cancel(); worker = nil; finishDeadline?.cancel(); finishDeadline = nil
        bluetooth?.cancel(); bluetooth = nil
        let client = transport; transport = nil
        Task { await client?.cancel() }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        level = 0; readyToSpeak = false; message = "已取消，可重新开始；未报告录音完成"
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
        trace("failed", details: (bluetooth?.diagnostics ?? [:]).merging(["error": describe(error)]) { _, latest in latest })
        lifecycle.fail(); state = lifecycle.phase
        stopCapture(); worker?.cancel(); worker = nil; finishDeadline?.cancel(); finishDeadline = nil
        bluetooth?.cancel(); bluetooth = nil
        let client = transport; transport = nil
        Task { await client?.cancel() }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        level = 0; readyToSpeak = false; message = describe(error)
        log.error("Capture failed: \(self.message, privacy: .public)")
    }
    private func describe(_ error: any Error) -> String {
        if let failure = error as? ProtocolFailure { return failure.message }
        let ns = error as NSError
        log.error("Error domain=\(ns.domain, privacy: .public) code=\(ns.code)")
        return error.localizedDescription
    }
}
