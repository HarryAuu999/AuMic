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
    private var link = BLELinkLifetime()
    private var subscriptionOwner: UUID?
    private var recording = BLERecordingState()
    private var keyInFlight: Bool { link.operation != nil }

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
        guard let channel = ReturnChannel(key) else { return false }
        return try await controlRequest(until: deadline, message: "回车未确认", make: {
            channel.command(for: $0, action: action)
        }, decode: { challenge, _, response in
            channel.confirm(response, for: challenge, action: action)
        }) ?? false
    }

    func profile(key: Data, token: String, until deadline: ContinuousClock.Instant) async throws -> WatchPage? {
        guard let channel = ReturnChannel(key) else { return nil }
        return try await controlRequest(until: deadline, message: "配置未确认", make: {
            channel.profileCommand(token, challenge: $0)
        }, decode: { _, command, response in
            try channel.openPage(response, binding: command)
        })
    }

    // All control requests use one challenge, at most one write and one receipt.
    // Only preparation of a new idle connection may follow an ambiguous result.
    private func controlRequest<Result>(until deadline: ContinuousClock.Instant, message: String,
                                        make: (Data) -> Data?,
                                        decode: (Data, Data, Data) throws -> Result?) async throws -> Result? {
        guard !Task.isCancelled, ContinuousClock.now < deadline, hasSubscribedLink,
              connectionStage == "subscribed", let peripheral, let control, let receipt,
              peripheral.maximumWriteValueLength(for: .withResponse) >= 32,
              let operation = link.reserve() else { return nil }
        defer { link.finish(operation) }
        do {
            keyResponse = nil
            peripheral.readValue(for: control)
            try await wait(until: deadline, description: message) { keyResponse != nil }
            guard hasSubscribedLink, self.peripheral === peripheral, let challenge = keyResponse,
                  let command = make(challenge), link.authorizeWrite(operation) else { return nil }
            keyWrite = nil
            peripheral.writeValue(command, for: control, type: .withResponse)
            try await wait(until: deadline, description: message) { keyWrite != nil }
            guard link.operation == operation, keyWrite == true else { return nil }
            keyResponse = nil
            peripheral.readValue(for: receipt)
            try await wait(until: deadline, description: message) { keyResponse != nil }
            return try decode(challenge, command, keyResponse ?? Data())
        } catch {
            if link.abandon(operation) { detachRadio() }
            throw error
        }
    }
    private var failure: (any Error)?
    private var connectionStage = "scan"
    private var connectionRoute = "scan"
    private var connectionStartedAt = ContinuousClock.now
    private var connectionTimings: [String: String] = [:]
    private var quickConnectDeadline: ContinuousClock.Instant?
    // The app has one configured receiver. Give a failed cached route time to recover.
    private static var retryCachedReceiverAfter: ContinuousClock.Instant?
    private let useCachedReceiver = CommandLine.arguments.contains("--ble-cached-connect") &&
        !CommandLine.arguments.contains("--d-scan-only")
    private var acknowledgedFrames: Int { recording.progress.acknowledgedFrames }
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

    #endif
    private let service = CBUUID(string: BLEAudioWire.service(token: LocalConfig.token))
    private var cacheKey: String { "AuMicReceiverPeripheral.\(service.uuidString)" }
    private var queuedFrames: Int { recording.capturedFrames - acknowledgedFrames }
    var snapshot: Snapshot {
        Snapshot(receivedFrames: acknowledgedFrames, queuedFrames: queuedFrames,
                 readyForSpeech: BLEProgress.readyForSpeech(acknowledgedFrames: acknowledgedFrames, queuedFrames: queuedFrames),
                 highWaterFrames: recording.peakQueueFrames,
                 stopToAckMS: recording.stopToAckMS, receiverSessionID: recording.receiverSessionID, diagnostics: diagnostics)
    }
    var diagnostics: [String: String] {
        var details = connectionTimings
        #if DEBUG
        details["canSendWithoutResponse"] = peripheral.map { String($0.canSendWriteWithoutResponse) }
        details["writeReadyCallbacks"] = String(recording.writeReadyCallbacks)
        if let blockedSince = recording.writeBlockedSince {
            details["pendingWriteBlockedMs"] = String(BLEAudioWire.milliseconds(blockedSince.duration(to: .now)))
        }
        #endif
        details.merge([
            "capturedFrames": String(recording.capturedFrames),
            "submittedFrames": String(recording.sentFrames),
            "acknowledgedFrames": String(acknowledgedFrames),
            "progressReads": String(recording.progressReads),
            "peakQueueFrames": String(recording.peakQueueFrames),
            "encodedBytes": String(recording.encodedBytes),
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
    private var millisecondsSinceStop: Int {
        recording.stoppedAt.map { BLEAudioWire.milliseconds($0.duration(to: .now)) } ?? 0
    }

    var hasSubscribedLink: Bool {
        link.subscribed && failure == nil && peripheral?.state == .connected && status?.isNotifying == true && stream != nil
    }

    /// Prepare the radio link only. The recording request belongs to an explicit start.
    func prepareStandby() async throws {
        try await prepareLink(until: .now.advanced(by: .seconds(4)))
    }

    func connect(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        // A tap may take ownership before the idle poll hands off its result.
        let replacingSlowStandby = slowStandby
        if replacingSlowStandby || keyInFlight { cancel() }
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
        try await wait(until: deadline, description: "Mac 未确认蓝牙录音请求") { recording.ready }
        try await waitForAudioLink(until: min(deadline, .now.advanced(by: BLEStartupReadiness.timeout)))
    }

    private func waitForAudioLink(until deadline: ContinuousClock.Instant) async throws {
        guard let peripheral, let status, status.properties.contains(.read) else {
            throw ProtocolFailure(409, "Mac 接收端无法检查蓝牙收音连接")
        }
        connectionStage = "checkingLatency"
        recording.startupReadiness = BLEStartupReadiness()
        defer { recording.startupReadiness = nil }
        try await wait(until: deadline, description: "蓝牙连接速度还不够，暂未开始收音，请重试") {
            let now = ContinuousClock.now
            if recording.startupReadiness?.isReady(at: now) == true, peripheral.canSendWriteWithoutResponse { return true }
            if recording.startupReadiness?.beginProbe(at: now) == true { peripheral.readValue(for: status) }
            return false
        }
        markConnection("audioLinkReadyMs")
        connectionStage = "ready"
    }

    private func prepareLink(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        if hasSubscribedLink { return }
        cancel()
        let owner = link.generation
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
            guard owner == link.generation else { throw CancellationError() }
            cancel()
            if (error as? ProtocolFailure)?.status == 504 {
                throw ProtocolFailure(504, connectionStage == "scan" ? "找不到 Mac 的蓝牙接收端" : "Mac 蓝牙连接准备超时")
            }
            throw error
        }
    }

    @discardableResult func enqueue(_ data: Data, stoppedAt: ContinuousClock.Instant?) throws -> Snapshot {
        try Task.checkCancellation()
        guard recording.acceptsStatus, recording.finishSentAt == nil else { throw CancellationError() }
        guard data.count.isMultiple(of: 2) else { throw ProtocolFailure(400, "蓝牙 PCM 数据无效") }
        try check()
        if let stoppedAt { markStopped(at: stoppedAt) }
        let newFrames = data.count / 2
        guard recording.capturedFrames + newFrames <= BLEAudioWire.maxFrames else { throw ProtocolFailure(413, "录音达到 WAV 文件大小上限") }
        guard newFrames <= CaptureLimits.queuedFrames - queuedFrames else {
            throw ProtocolFailure(503, "蓝牙积压超过 \(CaptureLimits.queuedAudioSeconds) 秒")
        }
        if queuedFrames == 0 && newFrames > 0 { recording.progress.beginWaiting(at: .now) }
        recording.capturedFrames += newFrames
        recording.peakQueueFrames = max(recording.peakQueueFrames, queuedFrames)
        recording.pending.append(data)
        pump()
        return snapshot
    }

    private func markStopped(at time: ContinuousClock.Instant) {
        guard recording.stoppedAt == nil else { return }
        recording.stoppedAt = time
        recording.pendingStop = true
        pump()
    }

    func finish() async throws -> Snapshot {
        guard let stopTime = recording.stoppedAt else { throw ProtocolFailure(409, "蓝牙停录尚未开始") }
        let deadline = stopTime.advanced(by: .seconds(CaptureLimits.finishingSeconds))
        try await wait(until: deadline, description: "Mac 未收齐蓝牙音频") {
            pump()
            return !recording.pendingStop && recording.pending.isEmpty && peripheral?.canSendWriteWithoutResponse == true
        }
        guard let peripheral, let stream else { throw ProtocolFailure(503, "蓝牙连接已断开") }
        let metrics = BLEAudioWire.packet(.finish, recording.peakQueueFrames, payload: BLEAudioWire.packet(.finish, millisecondsSinceStop))
        recording.finishSentAt = .now
        markConnection("finishSentMs")
        peripheral.writeValue(BLEAudioWire.packet(.finish, recording.capturedFrames, payload: metrics), for: stream, type: .withoutResponse)
        try await wait(until: deadline, description: "Mac 未确认蓝牙尾音") { recording.complete }
        return snapshot
    }

    func returnToStandby() -> Bool {
        // A terminal notification follows all progress notifications on this link.
        // Use a fresh link if a read response could still arrive for the old recording.
        guard hasSubscribedLink, recording.recycle() else { return false }
        standbyHealth.didSubscribe(at: .now)
        connectionStage = "subscribed"
        connectionRoute = "reused"
        connectionStartedAt = .now
        connectionTimings.removeAll()
        return true
    }

    func cancel() {
        link.invalidate()
        detachRadio()
    }

    private func detachRadio() {
        subscriptionOwner = nil
        keyResponse = nil
        keyWrite = nil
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
        guard recording.ready, !recording.complete, let peripheral, peripheral.state == .connected, let stream else { return }
        recording.ready = false
        recording.awaitingAbortResponse = true
        peripheral.writeValue(BLEAudioWire.packet(.abort, 0), for: stream, type: .withResponse)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        while recording.awaitingAbortResponse, peripheral.state == .connected, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
        }
    }

    private func check() throws {
        if let failure { throw failure }
        let now = ContinuousClock.now
        let timeout = CaptureLimits.bluetoothProgressSeconds
        if queuedFrames > 0 && recording.progress.lastAdvance.duration(to: now) > .seconds(timeout) {
            throw ProtocolFailure(504, "Mac 超过 \(timeout) 秒没有确认蓝牙音频")
        }
        // Even if every frame is confirmed, the terminal result may have been missed.
        // Give the normal notification time to arrive before polling for it.
        let waitingForResult = recording.finishSentAt.map { $0.duration(to: now) >= .milliseconds(750) } ?? false
        if recording.sentFrames > acknowledgedFrames || waitingForResult, recording.ready, !recording.complete,
           let peripheral, let status, status.properties.contains(.read),
           peripheral.state == .connected {
            // One read can recover a lost receipt. Repeating it while the same
            // audio is blocked adds GATT work without putting any new PCM on the link.
            let blocked = !waitingForResult && !recording.pending.isEmpty && !peripheral.canSendWriteWithoutResponse
            guard !blocked || recording.lastBlockedProgressReadFrame != recording.sentFrames else { return }
            guard recording.progress.shouldRead(at: now) else { return }
            recording.lastBlockedProgressReadFrame = blocked ? recording.sentFrames : nil
            recording.progressReads += 1
            peripheral.readValue(for: status)
        }
    }

    private func wait(until deadline: ContinuousClock.Instant, description: String, condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let owner = link.generation
        while true {
            guard link.generation == owner else { throw CancellationError() }
            try Task.checkCancellation()
            try check()
            let now = clock.now
            guard now < deadline else { throw ProtocolFailure(504, description) }
            if condition() { return }
            try await clock.sleep(until: min(deadline, now.advanced(by: .milliseconds(20))))
        }
    }

    private func pump() {
        guard recording.ready, failure == nil, let peripheral, let stream else { return }
        if recording.pendingStop, peripheral.canSendWriteWithoutResponse {
            peripheral.writeValue(BLEAudioWire.packet(.stopped, recording.sentFrames), for: stream, type: .withoutResponse)
            recording.pendingStop = false
        }
        let maxPayload = peripheral.maximumWriteValueLength(for: .withoutResponse) - BLEAudioWire.headerSize
        let maxPCMBytes = BLEADPCM.frameCapacity(bytes: maxPayload) * 2
        guard maxPCMBytes > 0 else { failure = ProtocolFailure(503, "蓝牙写入长度太小"); return }
        while peripheral.canSendWriteWithoutResponse, !recording.pending.isEmpty,
              recording.pending.count >= maxPCMBytes || recording.stoppedAt != nil {
            let count = min(maxPCMBytes, recording.pending.count)
            do {
                let payload = try recording.encoder.encode(recording.pending.prefix(count))
                let packet = BLEAudioWire.packet(.adpcm, recording.sentFrames, payload: payload)
                if recording.sentFrames == 0 { markConnection("firstAudioSentMs") }
                peripheral.writeValue(packet, for: stream, type: .withoutResponse)
                recording.encodedBytes += payload.count
                recording.pending.removeFirst(count)
                if recording.pending.isEmpty { recording.pending = Data() }
                recording.sentFrames += count / 2
                #if DEBUG
                recording.writeBlockedSince = nil
                markConnection("lastAudioSentMs")
                #endif
            } catch {
                failure = error
                return
            }
        }
        #if DEBUG
        let hasSendableAudio = recording.pending.count >= maxPCMBytes || (!recording.pending.isEmpty && recording.stoppedAt != nil)
        if hasSendableAudio && !peripheral.canSendWriteWithoutResponse {
            if recording.writeBlockedSince == nil { recording.writeBlockedSince = .now }
        } else {
            recording.writeBlockedSince = nil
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
        detachRadio()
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
        guard central === self.central, peripheral === self.peripheral, !recording.complete else { return }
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
        subscriptionOwner = link.generation
        connectionStage = "subscribe"
        markConnection("characteristicsDiscoveredMs")
        peripheral.setNotifyValue(true, for: status)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard peripheral === self.peripheral, characteristic === status, connectionStage == "subscribe",
              let subscriptionOwner, subscriptionOwner == link.generation else { return }
        if let error { rejectConnection(error); return }
        guard characteristic.isNotifying, stream != nil else {
            rejectConnection(ProtocolFailure(503, "Mac 未接受蓝牙状态订阅"))
            return
        }
        standbyHealth.didSubscribe(at: .now)
        connectionStage = "subscribed"
        link.subscribe(subscriptionOwner)
        markConnection("subscribedMs")
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard peripheral === self.peripheral else { return }
        if characteristic === control {
            if keyInFlight { keyWrite = error == nil }
            return
        }
        guard characteristic === stream else { return }
        if recording.awaitingAbortResponse {
            recording.awaitingAbortResponse = false
            return
        }
        guard connectionStage == "begin" else { return }
        if let error { failure = error; return }
        connectionStage = "ready"
        markConnection("beginAcknowledgedMs")
        recording.ready = true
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
        guard recording.acceptsStatus, peripheral === self.peripheral, characteristic === status else { return }
        let packet = characteristic.value.flatMap { try? BLEAudioWire.read($0) }
        if recording.startupReadiness != nil, error != nil || packet?.kind != .failed {
            let valid = error == nil && packet?.kind == .progress && packet?.value == 0
            if let duration = recording.startupReadiness?.receive(at: .now, valid: valid) {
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
            if packet.kind == .complete, recording.finishSentAt == nil { return }
            let previous = recording.progress.acknowledgedFrames
            let firstProgress = recording.progress.acknowledgedFrames == 0 && packet.value > 0
            do { try recording.progress.receive(packet.value, sent: recording.sentFrames, at: .now) }
            catch { failure = error; return }
            if acknowledgedFrames > previous { recording.lastBlockedProgressReadFrame = nil }
            if firstProgress { markConnection("firstAudioConfirmedMs") }
            if packet.kind == .complete {
                recording.stopToAckMS = millisecondsSinceStop
                recording.complete = packet.value == recording.capturedFrames
                if recording.complete { recording.receiverSessionID = BLEAudioWire.sessionID(from: packet.payload) }
                if !recording.complete { failure = ProtocolFailure(409, "Mac 未收齐蓝牙音频") }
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
        recording.writeReadyCallbacks += 1
        markConnection("lastWriteReadyCallbackMs")
        #endif
        pump()
    }
}
