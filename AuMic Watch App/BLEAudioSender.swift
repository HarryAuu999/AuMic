@preconcurrency import CoreBluetooth
import Foundation

@globalActor actor BluetoothSendActor {
    static let shared = BluetoothSendActor()
    nonisolated let queue = DispatchSerialQueue(label: "AuMic.bluetooth-send", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
}

/// The sender and Core Bluetooth delegate callbacks use the same serial executor.
@BluetoothSendActor final class BLEAudioSender: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    struct Snapshot: Sendable {
        let receivedFrames: Int
        let queuedFrames: Int
        let readyForSpeech: Bool
        let highWaterFrames: Int
        let stopToAckMS: Int
        let receiverSessionID: String?
        let diagnostics: [String: String]
    }
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var stream: CBCharacteristic?
    private var status: CBCharacteristic?
    // Optional control I/O never changes readiness, flow control or audio errors.
    private var control: CBCharacteristic?
    private var receipt: CBCharacteristic?
    private var keyResponse: Data?
    private var keyWrite: Bool?
    private var keyInFlight = false
    private var keyUnavailable = false

    private var modeCharacteristic: CBCharacteristic?
    private var modeReply: Data?
    private var readingMode = false
    private var standbyHealth = BLEStandbyHealth()
    var slowStandby: Bool {
        connectionStage == "subscribed" && !keyInFlight && standbyHealth.needsReplacement(at: .now)
    }
    func idleMode() async throws -> Data? {
        guard hasSubscribedLink, connectionStage == "subscribed", !readingMode, !keyInFlight,
              !slowStandby, let peripheral, let modeCharacteristic else { return nil }
        readingMode = true
        defer { readingMode = false }
        modeReply = nil
        standbyHealth.startRead(at: .now)
        peripheral.readValue(for: modeCharacteristic)
        try await wait(until: .now.advanced(by: .seconds(1)), description: "未收到 Mac 状态") { modeReply != nil || slowStandby }
        return modeReply
    }

    func pressReturn(key: Data, action: ReturnChannel.Action, until deadline: ContinuousClock.Instant) async throws -> Bool {
        guard !Task.isCancelled, ContinuousClock.now < deadline, hasSubscribedLink, !keyInFlight, !keyUnavailable,
              let channel = ReturnChannel(key), let peripheral else { return false }
        keyInFlight = true
        defer { keyInFlight = false }
        do {
            guard let control, let receipt, peripheral.maximumWriteValueLength(for: .withResponse) >= 32 else { return false }
            keyResponse = nil
            peripheral.readValue(for: control)
            try await wait(until: deadline, description: "回车未确认") { keyResponse != nil }
            guard hasSubscribedLink, self.peripheral === peripheral, let challenge = keyResponse, let command = channel.command(for: challenge, action: action) else { return false }
            keyWrite = nil
            peripheral.writeValue(command, for: control, type: .withResponse)
            try await wait(until: deadline, description: "回车未确认") { keyWrite != nil }
            guard keyWrite == true else { return false }
            keyResponse = nil
            peripheral.readValue(for: receipt)
            try await wait(until: deadline, description: "回车未确认") { keyResponse != nil }
            return channel.confirm(keyResponse ?? Data(), for: challenge, action: action)
        } catch {
            // Late callbacks cannot be attributed to a new key on this connection.
            keyUnavailable = true
            throw error
        }
    }
    func profile(key: Data, token: String, until deadline: ContinuousClock.Instant) async throws -> WatchPage? {
        guard !Task.isCancelled, ContinuousClock.now < deadline, hasSubscribedLink, !keyInFlight, !keyUnavailable,
              let channel = ReturnChannel(key), let peripheral else { return nil }
        keyInFlight = true
        defer { keyInFlight = false }
        do {
            guard let control, let receipt, peripheral.maximumWriteValueLength(for: .withResponse) >= 32 else { return nil }
            keyResponse = nil
            peripheral.readValue(for: control)
            try await wait(until: deadline, description: "配置未确认") { keyResponse != nil }
            guard hasSubscribedLink, self.peripheral === peripheral, let challenge = keyResponse, let command = channel.profileCommand(token, challenge: challenge) else { return nil }
            keyWrite = nil
            peripheral.writeValue(command, for: control, type: .withResponse)
            try await wait(until: deadline, description: "配置未确认") { keyWrite != nil }
            guard keyWrite == true else { return nil }
            keyResponse = nil
            peripheral.readValue(for: receipt)
            try await wait(until: deadline, description: "配置未确认") { keyResponse != nil }
            return try channel.openPage(keyResponse ?? Data(), binding: command)
        } catch {
            // Late callbacks cannot be attributed to a new key on this connection.
            keyUnavailable = true
            throw error
        }
    }
    private var failure: (any Error)?
    private var ready = false
    private var connectionStage = "scan"
    private var connectionRoute = "scan"
    private var connectionStartedAt = ContinuousClock.now
    private var connectionTimings: [String: String] = [:]
    private var quickConnectDeadline: ContinuousClock.Instant?
    // The app has one configured receiver. Give a failed cached route time to recover.
    private static var retryCachedReceiverAfter: ContinuousClock.Instant?
    private let useCachedReceiver = CommandLine.arguments.contains("--ble-cached-connect") &&
        !CommandLine.arguments.contains("--d-scan-only")
    private var complete = false
    private var receiverSessionID: String?
    private var awaitingAbortResponse = false
    private var pending = Data()
    private var encoder = BLEADPCM.Encoder()
    private var encodedBytes = 0
    private var sentFrames = 0
    private var capturedFrames = 0
    private var progress = BLEProgress()
    private var startupReadiness: BLEStartupReadiness?
    private var acknowledgedFrames: Int { progress.acknowledgedFrames }
    private var progressReads = 0
    private var lastBlockedProgressReadFrame: Int?
    #if DEBUG
    private var observingExistingLinks = false

    /// Inspect Core Bluetooth's existing connections without scanning, connecting, or writing.
    func observeExistingAudioLink() async throws -> (samples: Int, matches: Int) {
        observingExistingLinks = true
        central = CBCentralManager(delegate: self, queue: BluetoothSendActor.shared.queue)
        defer {
            central?.delegate = nil
            central = nil
            observingExistingLinks = false
        }
        try await wait(until: .now.advanced(by: .seconds(4)), description: "蓝牙管理器未就绪") {
            central?.state == .poweredOn
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        var samples = 0
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard let central, central.state == .poweredOn else {
                throw ProtocolFailure(503, "手表蓝牙已不可用")
            }
            samples += 1
            let matches = central.retrieveConnectedPeripherals(withServices: [service]).count
            if matches > 0 { return (samples, matches) }
            try await Task.sleep(for: .milliseconds(250))
        }
        return (samples, 0)
    }

    private var writeReadyCallbacks = 0
    private var writeBlockedSince: ContinuousClock.Instant?
    #endif
    private var pendingStop = false
    private var stoppedAt: ContinuousClock.Instant?
    private var finishSentAt: ContinuousClock.Instant?
    private var peakQueueFrames = 0
    private let service = CBUUID(string: BLEAudioWire.service(token: LocalConfig.token))
    private var cacheKey: String { "AuMicReceiverPeripheral.\(service.uuidString)" }
    private var queuedFrames: Int { capturedFrames - acknowledgedFrames }
    var snapshot: Snapshot {
        Snapshot(receivedFrames: acknowledgedFrames, queuedFrames: queuedFrames,
                 readyForSpeech: BLEProgress.readyForSpeech(acknowledgedFrames: acknowledgedFrames, queuedFrames: queuedFrames),
                 highWaterFrames: peakQueueFrames,
                 stopToAckMS: stopToAckMS, receiverSessionID: receiverSessionID, diagnostics: diagnostics)
    }
    var diagnostics: [String: String] {
        var details = connectionTimings
        #if DEBUG
        details["canSendWithoutResponse"] = peripheral.map { String($0.canSendWriteWithoutResponse) }
        details["writeReadyCallbacks"] = String(writeReadyCallbacks)
        if let writeBlockedSince {
            details["pendingWriteBlockedMs"] = String(BLEAudioWire.milliseconds(writeBlockedSince.duration(to: .now)))
        }
        #endif
        details.merge([
            "capturedFrames": String(capturedFrames),
            "submittedFrames": String(sentFrames),
            "acknowledgedFrames": String(acknowledgedFrames),
            "progressReads": String(progressReads),
            "peakQueueFrames": String(peakQueueFrames),
            "encodedBytes": String(encodedBytes),
            "connectionStage": connectionStage,
            "connectionRoute": connectionRoute
        ], uniquingKeysWith: { _, current in current })
        return details
    }
    private func markConnection(_ name: String) {
        #if DEBUG
        connectionTimings[name] = String(BLEAudioWire.milliseconds(connectionStartedAt.duration(to: .now)))
        #endif
    }
    private(set) var stopToAckMS = 0
    private var millisecondsSinceStop: Int {
        stoppedAt.map { BLEAudioWire.milliseconds($0.duration(to: .now)) } ?? 0
    }

    var hasSubscribedLink: Bool {
        failure == nil && peripheral?.state == .connected && status?.isNotifying == true && stream != nil
    }

    /// Prepare the radio link only. The recording request belongs to an explicit start.
    func prepareStandby() async throws {
        try await prepareLink(until: .now.advanced(by: .seconds(4)))
    }

    func connect(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        // A tap may take ownership before the idle poll hands off its result.
        let replacingSlowStandby = slowStandby
        if replacingSlowStandby { cancel() }
        let wasPrepared = hasSubscribedLink
        #if DEBUG
        var attempts = 0
        var timedOutStage: String?
        #endif
        try await BLELinkPreparation.prepare(until: deadline) { attemptDeadline in
            #if DEBUG
            attempts += 1
            defer {
                connectionTimings["preparationAttempts"] = String(attempts)
                connectionTimings["firstPreparationTimeoutStage"] = timedOutStage
            }
            #endif
            do {
                try await prepareLink(until: attemptDeadline)
            } catch {
                #if DEBUG
                if attempts == 1 {
                    if (error as? ProtocolFailure)?.status == 504 { timedOutStage = connectionStage }
                    if BLELinkPreparation.isEncryptionTimeout(error) {
                        connectionTimings["firstPreparationError"] = "encryptionTimedOut"
                    }
                }
                #endif
                throw error
            }
        }
        try Task.checkCancellation()
        guard .now < deadline, let peripheral, let stream else {
            throw ProtocolFailure(504, "蓝牙准备超时")
        }
        #if DEBUG
        connectionTimings["usedPreparedLink"] = String(wasPrepared)
        if replacingSlowStandby { connectionTimings["slowStandbyReplaced"] = "tap" }
        #endif
        connectionStage = "begin"
        markConnection("beginSentMs")
        // Never retry a begin whose acknowledgement could have been lost.
        peripheral.writeValue(BLEAudioWire.begin(token: LocalConfig.token), for: stream, type: .withResponse)
        try await wait(until: deadline, description: "Mac 未确认蓝牙录音请求") { ready }
        try await waitForAudioLink(until: min(deadline, .now.advanced(by: BLEStartupReadiness.timeout)))
    }

    private func waitForAudioLink(until deadline: ContinuousClock.Instant) async throws {
        guard let peripheral, let status, status.properties.contains(.read) else {
            throw ProtocolFailure(409, "Mac 接收端无法检查蓝牙收音连接")
        }
        connectionStage = "checkingLatency"
        startupReadiness = BLEStartupReadiness()
        defer { startupReadiness = nil }
        try await wait(until: deadline, description: "蓝牙连接速度还不够，暂未开始收音，请重试") {
            let now = ContinuousClock.now
            if startupReadiness?.isReady(at: now) == true, peripheral.canSendWriteWithoutResponse { return true }
            if startupReadiness?.beginProbe(at: now) == true { peripheral.readValue(for: status) }
            return false
        }
        markConnection("audioLinkReadyMs")
        connectionStage = "ready"
    }

    private func prepareLink(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        if hasSubscribedLink { return }
        cancel()
        failure = nil
        connectionStage = "scan"
        connectionRoute = "scan"
        connectionTimings.removeAll()
        connectionStartedAt = .now
        central = CBCentralManager(delegate: self, queue: BluetoothSendActor.shared.queue)
        do {
            try await wait(until: deadline, description: "蓝牙准备超时") {
                if let deadline = quickConnectDeadline, ContinuousClock.now >= deadline { scanAfterQuickConnect(reason: "timeout") }
                return connectionStage == "subscribed" && hasSubscribedLink
            }
        } catch {
            cancel()
            if (error as? ProtocolFailure)?.status == 504 {
                throw ProtocolFailure(504, connectionStage == "scan" ? "找不到 Mac 的蓝牙接收端" : "Mac 蓝牙连接准备超时")
            }
            throw error
        }
    }

    @discardableResult func enqueue(_ data: Data, stoppedAt: ContinuousClock.Instant?) throws -> Snapshot {
        try Task.checkCancellation()
        guard data.count.isMultiple(of: 2) else { throw ProtocolFailure(400, "蓝牙 PCM 数据无效") }
        try check()
        if let stoppedAt { markStopped(at: stoppedAt) }
        let newFrames = data.count / 2
        guard capturedFrames + newFrames <= BLEAudioWire.maxFrames else { throw ProtocolFailure(413, "录音达到 WAV 文件大小上限") }
        guard newFrames <= CaptureLimits.queuedFrames - queuedFrames else {
            throw ProtocolFailure(503, "蓝牙积压超过 \(CaptureLimits.queuedAudioSeconds) 秒")
        }
        if queuedFrames == 0 && newFrames > 0 { progress.beginWaiting(at: .now) }
        capturedFrames += newFrames
        peakQueueFrames = max(peakQueueFrames, queuedFrames)
        pending.append(data)
        pump()
        return snapshot
    }

    private func markStopped(at time: ContinuousClock.Instant) {
        guard stoppedAt == nil else { return }
        stoppedAt = time
        pendingStop = true
        pump()
    }

    func finish() async throws -> Snapshot {
        guard let stoppedAt else { throw ProtocolFailure(409, "蓝牙停录尚未开始") }
        let deadline = stoppedAt.advanced(by: .seconds(CaptureLimits.finishingSeconds))
        try await wait(until: deadline, description: "Mac 未收齐蓝牙音频") {
            pump()
            return !pendingStop && pending.isEmpty && peripheral?.canSendWriteWithoutResponse == true
        }
        guard let peripheral, let stream else { throw ProtocolFailure(503, "蓝牙连接已断开") }
        let metrics = BLEAudioWire.packet(.finish, peakQueueFrames, payload: BLEAudioWire.packet(.finish, millisecondsSinceStop))
        finishSentAt = .now
        markConnection("finishSentMs")
        peripheral.writeValue(BLEAudioWire.packet(.finish, capturedFrames, payload: metrics), for: stream, type: .withoutResponse)
        try await wait(until: deadline, description: "Mac 未确认蓝牙尾音") { complete }
        return snapshot
    }

    func returnToStandby() -> Bool {
        // A terminal notification follows all progress notifications on this link.
        // Use a fresh link if a read response could still arrive for the old recording.
        guard ready, complete, hasSubscribedLink, pending.isEmpty, progressReads == 0 else { return false }
        ready = false
        complete = false
        receiverSessionID = nil
        encoder = BLEADPCM.Encoder()
        encodedBytes = 0
        sentFrames = 0
        capturedFrames = 0
        progress = BLEProgress()
        pendingStop = false
        stoppedAt = nil
        finishSentAt = nil
        lastBlockedProgressReadFrame = nil
        peakQueueFrames = 0
        stopToAckMS = 0

        standbyHealth.didSubscribe(at: .now)
        connectionStage = "subscribed"
        connectionRoute = "reused"
        connectionStartedAt = .now
        connectionTimings.removeAll()
        #if DEBUG
        writeReadyCallbacks = 0
        writeBlockedSince = nil
        #endif
        return true
    }

    func cancel() {
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        central?.delegate = nil
        peripheral?.delegate = nil
        peripheral = nil
        stream = nil
        status = nil
        modeCharacteristic = nil
        standbyHealth = BLEStandbyHealth()
        control = nil
        receipt = nil
        central = nil
        quickConnectDeadline = nil
    }

    func abort() async {
        defer { cancel() }
        guard ready, !complete, let peripheral, peripheral.state == .connected, let stream else { return }
        ready = false
        awaitingAbortResponse = true
        peripheral.writeValue(BLEAudioWire.packet(.abort, 0), for: stream, type: .withResponse)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        while awaitingAbortResponse, peripheral.state == .connected, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
        }
    }

    private func check() throws {
        if let failure { throw failure }
        let now = ContinuousClock.now
        let timeout = CaptureLimits.bluetoothProgressSeconds
        if queuedFrames > 0 && progress.lastAdvance.duration(to: now) > .seconds(timeout) {
            throw ProtocolFailure(504, "Mac 超过 \(timeout) 秒没有确认蓝牙音频")
        }
        // Even if every frame is confirmed, the terminal result may have been missed.
        // Give the normal notification time to arrive before polling for it.
        let waitingForResult = finishSentAt.map { $0.duration(to: now) >= .milliseconds(750) } ?? false
        if sentFrames > acknowledgedFrames || waitingForResult, ready, !complete,
           let peripheral, let status, status.properties.contains(.read),
           peripheral.state == .connected {
            // One read can recover a lost receipt. Repeating it while the same
            // audio is blocked adds GATT work without putting any new PCM on the link.
            let blocked = !waitingForResult && !pending.isEmpty && !peripheral.canSendWriteWithoutResponse
            guard !blocked || lastBlockedProgressReadFrame != sentFrames else { return }
            guard progress.shouldRead(at: now) else { return }
            lastBlockedProgressReadFrame = blocked ? sentFrames : nil
            progressReads += 1
            peripheral.readValue(for: status)
        }
    }

    private func wait(until deadline: ContinuousClock.Instant, description: String, condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        while true {
            try Task.checkCancellation()
            try check()
            let now = clock.now
            guard now < deadline else { throw ProtocolFailure(504, description) }
            if condition() { return }
            try await clock.sleep(until: min(deadline, now.advanced(by: .milliseconds(20))))
        }
    }

    private func pump() {
        guard ready, failure == nil, let peripheral, let stream else { return }
        if pendingStop, peripheral.canSendWriteWithoutResponse {
            peripheral.writeValue(BLEAudioWire.packet(.stopped, sentFrames), for: stream, type: .withoutResponse)
            pendingStop = false
        }
        let maxPayload = peripheral.maximumWriteValueLength(for: .withoutResponse) - BLEAudioWire.headerSize
        let maxPCMBytes = BLEADPCM.frameCapacity(bytes: maxPayload) * 2
        guard maxPCMBytes > 0 else { failure = ProtocolFailure(503, "蓝牙写入长度太小"); return }
        while peripheral.canSendWriteWithoutResponse, !pending.isEmpty,
              pending.count >= maxPCMBytes || stoppedAt != nil {
            let count = min(maxPCMBytes, pending.count)
            do {
                let payload = try encoder.encode(pending.prefix(count))
                let packet = BLEAudioWire.packet(.adpcm, sentFrames, payload: payload)
                if sentFrames == 0 { markConnection("firstAudioSentMs") }
                peripheral.writeValue(packet, for: stream, type: .withoutResponse)
                encodedBytes += payload.count
                pending.removeFirst(count)
                if pending.isEmpty { pending = Data() }
                sentFrames += count / 2
                #if DEBUG
                writeBlockedSince = nil
                markConnection("lastAudioSentMs")
                #endif
            } catch {
                failure = error
                return
            }
        }
        #if DEBUG
        let hasSendableAudio = pending.count >= maxPCMBytes || (!pending.isEmpty && stoppedAt != nil)
        if hasSendableAudio && !peripheral.canSendWriteWithoutResponse {
            if writeBlockedSince == nil { writeBlockedSince = .now }
        } else {
            writeBlockedSince = nil
        }
        #endif
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        switch central.state {
        case .poweredOn:
            #if DEBUG
            if observingExistingLinks { return }
            #endif
            guard self.peripheral == nil else { return }
            let inCooldown = Self.retryCachedReceiverAfter.map { $0 > ContinuousClock.now } ?? false
            if useCachedReceiver, !inCooldown, connectionRoute == "scan",
               let value = UserDefaults.standard.string(forKey: cacheKey), let identifier = UUID(uuidString: value),
               let known = central.retrievePeripherals(withIdentifiers: [identifier]).first {
                connectionRoute = "cached"
                markConnection("cachedAttemptMs")
                quickConnectDeadline = .now.advanced(by: .seconds(1))
                connect(known, using: central)
            } else {
                if inCooldown && useCachedReceiver && connectionRoute == "scan" { connectionRoute = "scan_during_cache_cooldown" }
                markConnection("scanStartedMs")
                central.scanForPeripherals(withServices: [service])
            }
        case .poweredOff, .unauthorized, .unsupported:
            failure = ProtocolFailure(503, "请检查手表蓝牙与 AuMic 的蓝牙权限")
        default: break
        }
    }

    private func scanAfterQuickConnect(reason: String) {
        guard quickConnectDeadline != nil else { return }
        #if DEBUG
        connectionTimings["cacheFallbackStage"] = connectionStage
        connectionTimings["cacheFallbackReason"] = reason
        #endif
        markConnection("cacheFallbackMs")
        Self.retryCachedReceiverAfter = .now.advanced(by: .seconds(60))
        // A new manager isolates the scan from callbacks for the cancelled cached attempt.
        cancel()
        UserDefaults.standard.removeObject(forKey: cacheKey)
        connectionRoute = "scan_after_cache"
        connectionStage = "scan"
        central = CBCentralManager(delegate: self, queue: BluetoothSendActor.shared.queue)
    }

    private func rejectConnection(_ error: any Error) {
        if quickConnectDeadline != nil { scanAfterQuickConnect(reason: "callback_failed") }
        else { failure = error }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard central === self.central, self.peripheral == nil else { return }
        central.stopScan()
        connect(peripheral, using: central)
    }

    private func connect(_ peripheral: CBPeripheral, using central: CBCentralManager) {
        connectionStage = "connect"
        if connectionRoute != "cached" { markConnection("scanFoundReceiverMs") }
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, peripheral === self.peripheral else { return }
        // The caller bounds service discovery and subscription; the cache timer only covers connecting.
        quickConnectDeadline = nil
        connectionStage = "discover"
        markConnection("peripheralConnectedMs")
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        guard central === self.central, peripheral === self.peripheral else { return }
        rejectConnection(error ?? ProtocolFailure(503, "无法连接 Mac 蓝牙"))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        guard central === self.central, peripheral === self.peripheral, !complete else { return }
        rejectConnection(error ?? ProtocolFailure(503, "Mac 蓝牙连接已断开"))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard peripheral === self.peripheral else { return }
        if let error { rejectConnection(error); return }
        guard let match = peripheral.services?.first(where: { $0.uuid == service }) else {
            rejectConnection(ProtocolFailure(503, "Mac 未发布 AuMic 蓝牙服务"))
            return
        }
        markConnection("serviceDiscoveredMs")
        peripheral.discoverCharacteristics([CBUUID(string: BLEAudioWire.stream), CBUUID(string: BLEAudioWire.status),
            CBUUID(string: ReturnChannel.control), CBUUID(string: ReturnChannel.receipt), CBUUID(string: ReturnChannel.mode)], for: match)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        guard peripheral === self.peripheral else { return }
        if let error { rejectConnection(error); return }
        guard let stream = service.characteristics?.first(where: { $0.uuid == CBUUID(string: BLEAudioWire.stream) }),
              let status = service.characteristics?.first(where: { $0.uuid == CBUUID(string: BLEAudioWire.status) }) else {
            rejectConnection(ProtocolFailure(503, "Mac 的 AuMic 蓝牙服务不完整"))
            return
        }
        modeCharacteristic = service.characteristics?.first { $0.uuid == CBUUID(string: ReturnChannel.mode) }
        control = service.characteristics?.first { $0.uuid == CBUUID(string: ReturnChannel.control) }
        receipt = service.characteristics?.first { $0.uuid == CBUUID(string: ReturnChannel.receipt) }
        self.stream = stream
        self.status = status
        connectionStage = "subscribe"
        markConnection("characteristicsDiscoveredMs")
        peripheral.setNotifyValue(true, for: status)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard peripheral === self.peripheral, characteristic.uuid == status?.uuid, connectionStage == "subscribe" else { return }
        if let error { rejectConnection(error); return }
        guard characteristic.isNotifying, stream != nil else {
            rejectConnection(ProtocolFailure(503, "Mac 未接受蓝牙状态订阅"))
            return
        }
        standbyHealth.didSubscribe(at: .now)
        connectionStage = "subscribed"
        markConnection("subscribedMs")
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard peripheral === self.peripheral else { return }
        if characteristic === control {
            if keyInFlight { keyWrite = error == nil }
            return
        }
        guard characteristic.uuid == stream?.uuid else { return }
        if awaitingAbortResponse {
            awaitingAbortResponse = false
            return
        }
        guard connectionStage == "begin" else { return }
        if let error { failure = error; return }
        connectionStage = "ready"
        markConnection("beginAcknowledgedMs")
        ready = true
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: cacheKey)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        if peripheral === self.peripheral, characteristic === modeCharacteristic {
            if readingMode && connectionStage == "subscribed", error == nil, let value = characteristic.value, !value.isEmpty {
                standbyHealth.response(at: .now)
                modeReply = value
            }
            return
        }
        if peripheral === self.peripheral, characteristic === control || characteristic === receipt {
            if keyInFlight { keyResponse = error == nil ? characteristic.value ?? Data() : Data() }
            return
        }
        guard ready, peripheral === self.peripheral, characteristic.uuid == status?.uuid else { return }
        let packet = characteristic.value.flatMap { try? BLEAudioWire.read($0) }
        if startupReadiness != nil, error != nil || packet?.kind != .failed {
            let valid = error == nil && packet?.kind == .progress && packet?.value == 0
            if let duration = startupReadiness?.receive(at: .now, valid: valid) {
                #if DEBUG
                connectionTimings["linkProbeRTTMs"] = String(BLEAudioWire.milliseconds(duration))
                #endif
            }
            return
        }
        // A read is a fallback. Progress timeout and disconnect remain authoritative.
        guard error == nil, let packet else { return }
        switch packet.kind {
        case .progress, .complete:
            if packet.kind == .complete, finishSentAt == nil { return }
            let previous = progress.acknowledgedFrames
            let firstProgress = progress.acknowledgedFrames == 0 && packet.value > 0
            do { try progress.receive(packet.value, sent: sentFrames, at: .now) }
            catch { failure = error; return }
            if acknowledgedFrames > previous { lastBlockedProgressReadFrame = nil }
            if firstProgress { markConnection("firstAudioConfirmedMs") }
            if packet.kind == .complete {
                stopToAckMS = millisecondsSinceStop
                complete = packet.value == capturedFrames
                if complete { receiverSessionID = BLEAudioWire.sessionID(from: packet.payload) }
                if !complete { failure = ProtocolFailure(409, "Mac 未收齐蓝牙音频") }
            }
        case .failed:
            let message = packet.payload == Data([BLEAudioWire.microphoneRecoveryRequired])
                ? "请在 Mac 上检查听写并恢复麦克风"
                : "蓝牙录音未完成，请查看 Mac"
            failure = ProtocolFailure(409, message)
        default: break
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        #if DEBUG
        writeReadyCallbacks += 1
        markConnection("lastWriteReadyCallbackMs")
        #endif
        pump()
    }
}
