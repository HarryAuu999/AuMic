import Foundation
import AuMicCore
@preconcurrency import CoreBluetooth

/// Receives Watch audio on the same serial queue as the receiver session store.
final class BLEAudioReceiver: NSObject, CBPeripheralManagerDelegate {
    private(set) var message = "蓝牙未开启"
    private weak var server: ReceiverCoordinator?
    private var sessionID: String?
    private var waitingForDrain = false
    private var manager: CBPeripheralManager?
    private var notify: CBMutableCharacteristic?
    private var serviceID: CBUUID?
    private var token = ""
    private var sender: CBCentral?
    private var modeReads: [UUID: Data] = [:]
    private var receipts: [UUID: Data] = [:]
    private var transfer: BLEAudioRecording?
    private var pendingStatus: (CBCentral, Data)?
    private var terminalStatus: [UUID: Data] = [:]
    private var lastReportedFrames = 0
    private let requestLowLatency = !CommandLine.arguments.contains("--ble-system-latency")
    private var recentMetrics: [(String, BLEAudioRecording.Metrics)] = []
    var metricsBySession: [String: BLEAudioRecording.Metrics] {
        var snapshots = Dictionary(uniqueKeysWithValues: recentMetrics)
        if let sessionID, let transfer { snapshots[sessionID] = transfer.metrics }
        return snapshots
    }
    func start(server: ReceiverCoordinator, queue: DispatchQueue, token: String) {
        guard manager == nil else { return }
        self.server = server
        self.token = token
        serviceID = CBUUID(string: BLEAudioWire.service(token: token))
        message = "正在开启蓝牙接收…"
        manager = CBPeripheralManager(delegate: self, queue: queue)
    }

    func stop() {
        if transfer != nil { fail("Mac 已关闭蓝牙接收", notifyWatch: false) }
        manager?.stopAdvertising()
        manager?.removeAllServices()
        manager?.delegate = nil
        manager = nil
        notify = nil
        pendingStatus = nil
        modeReads.removeAll()
        receipts.removeAll()
        terminalStatus.removeAll()
        message = "已关闭蓝牙接收。"
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            guard let serviceID else { return }
            let stream = CBMutableCharacteristic(type: CBUUID(string: BLEAudioWire.stream),
                properties: [.write, .writeWithoutResponse], value: nil, permissions: .writeable)
            let status = CBMutableCharacteristic(type: CBUUID(string: BLEAudioWire.status),
                properties: [.notify, .read], value: nil, permissions: .readable)
            let control = CBMutableCharacteristic(type: CBUUID(string: ReturnChannel.control),
                properties: [.read, .write], value: nil, permissions: [.readable, .writeable])
            let receipt = CBMutableCharacteristic(type: CBUUID(string: ReturnChannel.receipt),
                properties: [.read], value: nil, permissions: .readable)
            let mode = CBMutableCharacteristic(type: CBUUID(string: ReturnChannel.mode),
                properties: [.read], value: nil, permissions: .readable)
            let service = CBMutableService(type: serviceID, primary: true)
            service.characteristics = [stream, status, control, receipt, mode]
            notify = status
            peripheral.add(service)
        case .poweredOff, .resetting:
            connectionUnavailable(peripheral.state == .poweredOff ? "Mac 蓝牙已关闭" : "Mac 蓝牙已重置")
        case .unauthorized, .unsupported:
            connectionUnavailable("蓝牙无法使用。请检查 Mac 蓝牙和 AuMic 的蓝牙权限。")
        default: break
        }
    }

    private func connectionUnavailable(_ reason: String) {
        handleDisconnect(reason)
        notify = nil
        pendingStatus = nil
        modeReads.removeAll()
        receipts.removeAll()
        terminalStatus.removeAll()
        message = reason
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: (any Error)?) {
        if let error { stop(); message = error.localizedDescription; return }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [service.uuid]])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: (any Error)?) {
        if let error { stop(); message = error.localizedDescription; return }
        message = "蓝牙已就绪 · 等待手表"
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        if first.characteristic.uuid == CBUUID(string: ReturnChannel.control) {
            let peer = first.central.identifier
            guard requests.count == 1, first.offset == 0, let packet = first.value,
                  let reply = server?.receiveReturn(packet, peer: peer) else {
                peripheral.respond(to: first, withResult: .writeNotPermitted)
                return
            }
            receipts[peer] = reply
            peripheral.respond(to: first, withResult: .success)
            return
        }
        guard requests.allSatisfy({ $0.characteristic.uuid == CBUUID(string: BLEAudioWire.stream) }) else {
            peripheral.respond(to: first, withResult: .writeNotPermitted)
            return
        }
        if requests.count == 1, let data = first.value, data.first == BLEAudioWire.Kind.begin.rawValue {
            let started = ContinuousClock.now
            let accepted = begin(data, from: first.central)
            let elapsed = started.duration(to: .now)
            peripheral.respond(to: first, withResult: accepted ? .success : .writeNotPermitted)
            if accepted, let sessionID { server?.traceDictation("ble_begin_response", id: sessionID, elapsed: elapsed) }
            return
        }

        guard let transfer, requests.allSatisfy({
            $0.characteristic.uuid == CBUUID(string: BLEAudioWire.stream) &&
                $0.central.identifier == sender?.identifier && $0.value != nil && $0.offset == 0
        }) else {
            peripheral.respond(to: first, withResult: .writeNotPermitted)
            return
        }
        do {
            for data in requests.compactMap(\.value) {
                try receive(data, into: transfer, from: first.central)
                if self.transfer !== transfer { break }
            }
            peripheral.respond(to: first, withResult: .success)
        } catch {
            if !waitingForDrain { fail(error.localizedDescription) }
            peripheral.respond(to: first, withResult: .unlikelyError)
        }
    }

    // The response is returned on the same serial queue as the Core Bluetooth callback.
    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        let uuid = request.characteristic.uuid
        if uuid == CBUUID(string: ReturnChannel.mode) {
            guard let server else { peripheral.respond(to: request, withResult: .readNotPermitted); return }
            let peer = request.central.identifier
            if request.offset == 0 { modeReads[peer] = server.watchStatus }
            guard let data = modeReads[peer], request.offset <= data.count else {
                peripheral.respond(to: request, withResult: .invalidOffset); return
            }
            request.value = Data(data.dropFirst(request.offset))
            peripheral.respond(to: request, withResult: .success)
            return
        }
        if uuid == CBUUID(string: ReturnChannel.control) || uuid == CBUUID(string: ReturnChannel.receipt) {
            let peer = request.central.identifier
            if uuid == CBUUID(string: ReturnChannel.control) {
                guard request.offset == 0 else { peripheral.respond(to: request, withResult: .invalidOffset); return }
                receipts[peer] = nil
                request.value = server?.returnChallenge(peer)
            } else if let data = receipts[peer], request.offset <= data.count {
                request.value = Data(data.dropFirst(request.offset))
            }
            peripheral.respond(to: request, withResult: request.value == nil ? .readNotPermitted : .success)
            return
        }
        guard request.characteristic.uuid == notify?.uuid else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
            return
        }
        guard request.offset == 0 else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        let central = request.central.identifier
        let packet = central == sender?.identifier ? transfer?.progressPacket() : terminalStatus[central]
        guard let packet else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
            return
        }
        request.value = packet
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard requestLowLatency, characteristic.uuid == notify?.uuid else { return }
        // Request faster scheduling while Watch is preparing this connection.
        // The request is asynchronous and the Watch checks readiness independently.
        peripheral.setDesiredConnectionLatency(.low, for: central)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        server?.forgetReturn(central.identifier)
        modeReads[central.identifier] = nil
        receipts.removeValue(forKey: central.identifier)
        if sender?.identifier == central.identifier { handleDisconnect("手表蓝牙连接已断开") }
        if pendingStatus?.0.identifier == central.identifier { pendingStatus = nil }
        terminalStatus.removeValue(forKey: central.identifier)
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard let (central, data) = pendingStatus, let notify else { return }
        if peripheral.updateValue(data, for: notify, onSubscribedCentrals: [central]) { pendingStatus = nil }
    }

    private func begin(_ data: Data, from central: CBCentral) -> Bool {
        guard data == BLEAudioWire.begin(token: token), transfer == nil, pendingStatus == nil else { return false }
        do {
            guard let server else { return false }
            let recording = try server.beginBLE(lowLatencyRequested: requestLowLatency)
            terminalStatus.removeValue(forKey: central.identifier)
            sessionID = recording.id
            transfer = recording.recording
            sender = central
            lastReportedFrames = 0
            message = "手表已连接 · 等待音频"
            return true
        } catch { message = error.localizedDescription; return false }
    }

    private func receive(_ data: Data, into transfer: BLEAudioRecording, from central: CBCentral) throws {
        let packet = try BLEAudioWire.read(data)
        if packet.kind == .abort {
            guard packet.value == 0, packet.payload.isEmpty else { throw ProtocolFailure(400, "蓝牙取消消息无效") }
            if !waitingForDrain { fail("已在手表取消采集", notifyWatch: false) }
            return
        }
        guard !waitingForDrain else { throw ProtocolFailure(409, "蓝牙会话已结束收音") }
        switch packet.kind {
        case .adpcm:
            try transfer.append(offset: packet.value, payload: packet.payload, compressed: true)
            if packet.value == 0, let sessionID { server?.traceDictation("ble_first_audio_accepted", id: sessionID) }
            let frames = transfer.metrics.frames
            if frames - lastReportedFrames >= BLEAudioWire.ackInterval {
                let firstProgress = lastReportedFrames == 0
                lastReportedFrames = frames
                message = "蓝牙已收到 \(frames) 帧"
                send(.progress, frames: frames, to: central)
                if firstProgress, let sessionID { server?.traceDictation("ble_first_progress_queued", id: sessionID) }
            }
        case .stopped:
            try transfer.markStopped(offset: packet.value)
            message = "手表已停录 · 正在收齐尾音"
        case .finish:
            let metrics = try BLEAudioWire.read(packet.payload)
            let timing = try BLEAudioWire.read(metrics.payload)
            guard metrics.kind == .finish, timing.kind == .finish, timing.payload.isEmpty else {
                throw ProtocolFailure(400, "蓝牙收尾数据无效")
            }
            try transfer.finish(expectedFrames: packet.value, peakQueueFrames: metrics.value, watchElapsedMS: timing.value)
            waitingForDrain = true
            if let sessionID { server?.uploadedBLE(id: sessionID) }
        default: throw ProtocolFailure(400, "蓝牙音频消息顺序无效")
        }
    }

    func hasStopMarker(for id: String) -> Bool {
        sessionID == id && transfer?.metrics.framesAtStop != nil
    }

    func poll(sessions: [SessionSnapshot], playback: [PlaybackSnapshot], link: DictationLink) {
        guard let sessionID, let transfer else { return }
        let session = sessions.first { $0.sessionID == sessionID }
        let output = playback.first { $0.sessionID == sessionID }
        let needsRecovery = link.sessionID == sessionID && link.state == .uncertain
        if session?.state == "failed" || output?.state == "failed" || needsRecovery {
            fail(session?.error ?? output?.error ?? link.detail, needsRecovery: needsRecovery)
        } else if waitingForDrain && session?.state == "complete" {
            transfer.observeCompletedArchive()
            guard output?.state == "drained", link.sessionID != sessionID || link.state == .ended else { return }
            if let sender {
                // Older clients ignore the optional completion payload.
                let id = BLEAudioWire.sessionPayload(sessionID)
                let payload = id.count + BLEAudioWire.headerSize <= sender.maximumUpdateValueLength ? id : Data()
                send(.complete, frames: transfer.metrics.frames, to: sender, payload: payload)
            }
            message = "蓝牙尾音已播完"
            clearTransfer()
        }
    }

    private func handleDisconnect(_ reason: String) {
        if waitingForDrain {
            // A validated stop already arrived. Let Mac finish playback and end dictation.
            sender = nil
        } else {
            fail(reason, notifyWatch: false, audio: .drain)
        }
    }

    func timedOut(id: String) {
        if sessionID == id { fail("超过\(CaptureLimits.receiverIdleSeconds)秒没有收到蓝牙音频，会话未完成", audio: .drain) }
    }

    private func clearTransfer() {
        if let sessionID, let transfer {
            recentMetrics.append((sessionID, transfer.metrics))
            if recentMetrics.count > SessionStore.recentSessionLimit { recentMetrics.removeFirst() }
        }
        sessionID = nil
        waitingForDrain = false
        transfer = nil
        sender = nil
    }

    private func fail(_ error: String, notifyWatch: Bool = true, audio: SessionStore.IncompleteAudio = .drain,
                      needsRecovery: Bool = false) {
        guard let transfer else { return }
        transfer.fail(error, audio: audio)
        if let sessionID { server?.failedBLE(id: sessionID) }
        message = "蓝牙未收齐 · 已收 \(transfer.metrics.frames) 帧 · \(error)"
        if notifyWatch, let sender {
            let payload = needsRecovery ? Data([BLEAudioWire.microphoneRecoveryRequired]) : Data()
            send(.failed, frames: transfer.metrics.frames, to: sender, payload: payload)
        }
        clearTransfer()
    }

    private func send(_ kind: BLEAudioWire.Kind, frames: Int, to central: CBCentral, payload: Data = Data()) {
        guard let manager, let notify else { return }
        let data = BLEAudioWire.packet(kind, frames, payload: payload)
        // The same central can read the last terminal result if it missed the notification.
        if kind == .complete || kind == .failed { terminalStatus[central.identifier] = data }
        pendingStatus = manager.updateValue(data, for: notify, onSubscribedCentrals: [central]) ? nil : (central, data)
    }
}
