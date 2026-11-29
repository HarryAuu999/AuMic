import Foundation
import AuMicCore
@preconcurrency import CoreBluetooth

final class BLEAudioReceiver: NSObject, CBPeripheralManagerDelegate {
    private(set) var message = "蓝牙未开启"
    private weak var server: HTTPServer?
    private var sessionID: String?
    private var waitingForDrain = false
    private var manager: CBPeripheralManager?
    private var notify: CBMutableCharacteristic?
    private var serviceID: CBUUID?
    private var token = ""
    private var sender: CBCentral?
    private var transfer: BLEAudioRecording?
    private var pendingStatus: (CBCentral, Data)?
    private var lastReportedFrames = 0
    func start(server: HTTPServer, queue: DispatchQueue, token: String) {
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
        message = "已关闭蓝牙接收。"
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            guard let serviceID else { return }
            let stream = CBMutableCharacteristic(type: CBUUID(string: BLEAudioWire.stream),
                properties: [.write, .writeWithoutResponse], value: nil, permissions: .writeable)
            let status = CBMutableCharacteristic(type: CBUUID(string: BLEAudioWire.status),
                properties: .notify, value: nil, permissions: [])
            let service = CBMutableService(type: serviceID, primary: true)
            service.characteristics = [stream, status]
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
        if requests.count == 1, let data = first.value, data.first == BLEAudioWire.Kind.begin.rawValue {
            let accepted = begin(data, from: first.central)
            peripheral.respond(to: first, withResult: accepted ? .success : .writeNotPermitted)
            return
        }

        guard let transfer, requests.allSatisfy({ $0.central.identifier == sender?.identifier && $0.value != nil && $0.offset == 0 }) else {
            peripheral.respond(to: first, withResult: .writeNotPermitted)
            return
        }
        do {
            for data in requests.compactMap(\.value) {
                try receive(data, into: transfer, from: first.central)
            }
            peripheral.respond(to: first, withResult: .success)
        } catch {
            fail(error.localizedDescription)
            peripheral.respond(to: first, withResult: .unlikelyError)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        if sender?.identifier == central.identifier { handleDisconnect("手表蓝牙连接已断开") }
        if pendingStatus?.0.identifier == central.identifier { pendingStatus = nil }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard let (central, data) = pendingStatus, let notify else { return }
        if peripheral.updateValue(data, for: notify, onSubscribedCentrals: [central]) { pendingStatus = nil }
    }

    private func begin(_ data: Data, from central: CBCentral) -> Bool {
        guard data == BLEAudioWire.begin(token: token), transfer == nil, pendingStatus == nil else { return false }
        do {
            guard let server else { return false }
            let recording = try server.beginBLE()
            sessionID = recording.id
            transfer = recording.recording
            sender = central
            lastReportedFrames = 0
            message = "手表已连接 · 等待音频"
            return true
        } catch { message = error.localizedDescription; return false }
    }

    private func receive(_ data: Data, into transfer: BLEAudioRecording, from central: CBCentral) throws {
        guard !waitingForDrain else { throw ProtocolFailure(409, "蓝牙会话已结束收音") }
        let packet = try BLEAudioWire.read(data)
        switch packet.kind {
        case .audio, .adpcm:
            try transfer.append(offset: packet.value, payload: packet.payload, compressed: packet.kind == .adpcm)
            let frames = transfer.metrics.frames
            if frames - lastReportedFrames >= BLEAudioWire.ackInterval {
                lastReportedFrames = frames
                message = "蓝牙已收到 \(frames) 帧"
                send(.progress, frames: frames, to: central)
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

    func poll(sessions: [SessionSnapshot], playback: [PlaybackSnapshot], link: DictationLink) {
        guard let sessionID, let transfer else { return }
        let session = sessions.first { $0.sessionID == sessionID }
        let output = playback.first { $0.sessionID == sessionID }
        if session?.state == "failed" || output?.state == "failed" || (link.sessionID == sessionID && link.state == .uncertain) {
            fail(session?.error ?? output?.error ?? link.detail)
        } else if waitingForDrain && output?.state == "drained" {
            if let sender { send(.complete, frames: transfer.metrics.frames, to: sender) }
            message = "蓝牙尾音已播完"
            clearTransfer()
        }
    }

    private func handleDisconnect(_ reason: String) {
        if waitingForDrain {
            // A validated stop already arrived. Let Mac finish playback and end dictation.
            sender = nil
        } else {
            fail(reason, notifyWatch: false)
        }
    }

    private func clearTransfer() {
        sessionID = nil
        waitingForDrain = false
        transfer = nil
        sender = nil
    }

    private func fail(_ error: String, notifyWatch: Bool = true) {
        guard let transfer else { return }
        transfer.fail(error)
        if let sessionID { server?.abortBLE(id: sessionID, reason: error) }
        message = "蓝牙未收齐 · 已收 \(transfer.metrics.frames) 帧 · \(error)"
        if notifyWatch, let sender { send(.failed, frames: transfer.metrics.frames, to: sender) }
        clearTransfer()
    }

    private func send(_ kind: BLEAudioWire.Kind, frames: Int, to central: CBCentral) {
        guard let manager, let notify else { return }
        let data = BLEAudioWire.packet(kind, frames)
        pendingStatus = manager.updateValue(data, for: notify, onSubscribedCentrals: [central]) ? nil : (central, data)
    }
}
