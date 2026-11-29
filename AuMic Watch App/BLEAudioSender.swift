@preconcurrency import CoreBluetooth
import Foundation

/// Invoked on the main actor. Core Bluetooth callbacks use the same main queue.
@MainActor final class BLEAudioSender: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var stream: CBCharacteristic?
    private var failure: (any Error)?
    private var ready = false
    private var connectionStage = "scan"
    private var complete = false
    private var pending = Data()
    private var encoder = BLEADPCM.Encoder()
    private var encodedBytes = 0
    private var sentFrames = 0
    private var capturedFrames = 0
    private var acknowledgedFrames = 0
    private var pendingStop = false
    private var stoppedAt: ContinuousClock.Instant?
    private var peakQueueFrames = 0
    private var lastProgress = ContinuousClock.now
    private let service = CBUUID(string: BLEAudioWire.service(token: LocalConfig.token))
    var receivedFrames: Int { acknowledgedFrames }
    var queuedFrames: Int { capturedFrames - acknowledgedFrames }
    var highWaterFrames: Int { peakQueueFrames }
    var diagnostics: [String: String] {
        [
            "capturedFrames": String(capturedFrames),
            "submittedFrames": String(sentFrames),
            "acknowledgedFrames": String(acknowledgedFrames),
            "peakQueueFrames": String(peakQueueFrames),
            "encodedBytes": String(encodedBytes),
            "connectionStage": connectionStage
        ]
    }
    private(set) var stopToAckMS = 0
    private var millisecondsSinceStop: Int {
        stoppedAt.map { BLEAudioWire.milliseconds($0.duration(to: .now)) } ?? 0
    }

    func connect() async throws {
        central = CBCentralManager(delegate: self, queue: nil)
        do {
            try await wait(for: .seconds(12), description: "蓝牙准备超时") { ready }
        } catch let error as ProtocolFailure where error.status == 504 {
            throw ProtocolFailure(504, connectionStage == "scan" ? "找不到 Mac 的蓝牙接收端" : "Mac 未确认蓝牙录音请求")
        }
    }

    func enqueue(_ data: Data) throws {
        guard data.count.isMultiple(of: 2) else { throw ProtocolFailure(400, "蓝牙 PCM 数据无效") }
        try check()
        let newFrames = data.count / 2
        guard capturedFrames + newFrames <= BLEAudioWire.maxFrames else { throw ProtocolFailure(413, "录音达到 WAV 文件大小上限") }
        guard queuedFrames + newFrames <= 48_000 else { throw ProtocolFailure(503, "蓝牙积压超过 3 秒") }
        capturedFrames += newFrames
        peakQueueFrames = max(peakQueueFrames, queuedFrames)
        pending.append(data)
        pump()
    }

    func markStopped() {
        stoppedAt = .now
        pendingStop = true
        pump()
    }

    func finish() async throws {
        try await wait(for: .seconds(6), description: "Mac 未收齐蓝牙音频") {
            pump()
            return !pendingStop && pending.isEmpty && peripheral?.canSendWriteWithoutResponse == true
        }
        guard let peripheral, let stream else { throw ProtocolFailure(503, "蓝牙连接已断开") }
        let metrics = BLEAudioWire.packet(.finish, peakQueueFrames, payload: BLEAudioWire.packet(.finish, millisecondsSinceStop))
        peripheral.writeValue(BLEAudioWire.packet(.finish, capturedFrames, payload: metrics), for: stream, type: .withoutResponse)
        try await wait(for: .seconds(6), description: "Mac 未确认蓝牙尾音") { complete }
    }

    func cancel() {
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        central?.delegate = nil
        peripheral?.delegate = nil
        peripheral = nil
        central = nil
    }

    private func check() throws {
        if let failure { throw failure }
        if queuedFrames > 0, lastProgress.duration(to: .now) > .seconds(4) {
            throw ProtocolFailure(504, "Mac 超过 4 秒没有确认蓝牙音频")
        }
    }

    private func wait(for timeout: Duration, description: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            try Task.checkCancellation()
            try check()
            if condition() { return }
            guard ContinuousClock.now < deadline else { throw ProtocolFailure(504, description) }
            try await Task.sleep(for: .milliseconds(20))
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
                peripheral.writeValue(packet, for: stream, type: .withoutResponse)
                encodedBytes += payload.count
                pending.removeFirst(count)
                if pending.isEmpty { pending = Data() }
                sentFrames += count / 2
            } catch {
                failure = error
                return
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: central.scanForPeripherals(withServices: [service])
        case .poweredOff, .unauthorized, .unsupported:
            failure = ProtocolFailure(503, "请检查手表蓝牙与 AuMic 的蓝牙权限")
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        central.stopScan()
        connectionStage = "connect"
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectionStage = "discover"
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        failure = error ?? ProtocolFailure(503, "无法连接 Mac 蓝牙")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        if !complete { failure = error ?? ProtocolFailure(503, "Mac 蓝牙连接已断开") }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        if let error { failure = error; return }
        guard let match = peripheral.services?.first(where: { $0.uuid == service }) else {
            failure = ProtocolFailure(503, "Mac 未发布 AuMic 蓝牙服务")
            return
        }
        peripheral.discoverCharacteristics([CBUUID(string: BLEAudioWire.stream), CBUUID(string: BLEAudioWire.status)], for: match)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        if let error { failure = error; return }
        guard let stream = service.characteristics?.first(where: { $0.uuid == CBUUID(string: BLEAudioWire.stream) }),
              let status = service.characteristics?.first(where: { $0.uuid == CBUUID(string: BLEAudioWire.status) }) else {
            failure = ProtocolFailure(503, "Mac 的 AuMic 蓝牙服务不完整")
            return
        }
        self.stream = stream
        connectionStage = "subscribe"
        peripheral.setNotifyValue(true, for: status)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {
        if let error { failure = error; return }
        guard characteristic.isNotifying, let stream else { return }
        connectionStage = "begin"
        peripheral.writeValue(BLEAudioWire.begin(token: LocalConfig.token), for: stream, type: .withResponse)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard characteristic.uuid == stream?.uuid, connectionStage == "begin" else { return }
        if let error { failure = error; return }
        connectionStage = "ready"
        ready = true
        lastProgress = .now
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        if let error { failure = error; return }
        guard let data = characteristic.value, let packet = try? BLEAudioWire.read(data) else { return }
        switch packet.kind {
        case .progress, .complete:
            guard packet.value >= acknowledgedFrames, packet.value <= sentFrames else {
                failure = ProtocolFailure(409, "蓝牙确认帧数无效")
                return
            }
            if packet.value > acknowledgedFrames { lastProgress = .now }
            acknowledgedFrames = packet.value
            if packet.kind == .complete {
                stopToAckMS = millisecondsSinceStop
                complete = acknowledgedFrames == capturedFrames
                if !complete { failure = ProtocolFailure(409, "Mac 未收到全部蓝牙帧") }
            }
        case .failed:
            failure = ProtocolFailure(409, "Mac 拒绝蓝牙录音 · 已收 \(packet.value) 帧，请查看 Mac")
        default: break
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        pump()
    }
}
