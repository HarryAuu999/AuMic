import AppKit
import AuMicCore
@preconcurrency import CoreBluetooth
import SwiftUI

@MainActor final class BLEAudioReceiver: NSObject, ObservableObject, @preconcurrency CBPeripheralManagerDelegate {
    @Published private(set) var active = false
    @Published private(set) var message = "开启后，手表可找到这台 Mac。"
    @Published private(set) var recording: URL?
    private var manager: CBPeripheralManager?
    private var notify: CBMutableCharacteristic?
    private var serviceID: CBUUID?
    private var token = ""
    private var directory: URL?
    private var sender: CBCentral?
    private var transfer: BLEAudioRecording?
    private var pendingStatus: (CBCentral, Data)?
    private var lastReportedFrames = 0
    private var timeout: Task<Void, Never>?

    func start(root: URL) {
        do {
            let settings = try JSONDecoder().decode(LocalSettings.self, from: Data(contentsOf: root.appendingPathComponent(".local/config.json")))
            guard !settings.token.isEmpty else { throw ProtocolFailure(400, "缺少 AuMic 配置") }
            token = settings.token
            serviceID = CBUUID(string: BLEAudioWire.service(token: token))
            directory = root.appendingPathComponent(".local/ble-recordings", isDirectory: true)
            message = "正在开启蓝牙接收…"
            active = true
            manager = CBPeripheralManager(delegate: self, queue: nil)
        } catch { message = error.localizedDescription }
    }

    func stop() {
        if transfer != nil { fail("Mac 已关闭蓝牙接收", notifyWatch: false) }
        manager?.stopAdvertising()
        manager?.removeAllServices()
        manager?.delegate = nil
        manager = nil
        notify = nil
        pendingStatus = nil
        active = false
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
        case .poweredOff, .unauthorized, .unsupported:
            stop()
            message = "蓝牙无法使用。请检查 Mac 蓝牙和 AuMic 的蓝牙权限。"
        default: break
        }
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
        if sender?.identifier == central.identifier { fail("手表蓝牙连接已断开", notifyWatch: false) }
        if pendingStatus?.0.identifier == central.identifier { pendingStatus = nil }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard let (central, data) = pendingStatus, let notify else { return }
        if peripheral.updateValue(data, for: notify, onSubscribedCentrals: [central]) { pendingStatus = nil }
    }

    private func begin(_ data: Data, from central: CBCentral) -> Bool {
        guard data == BLEAudioWire.begin(token: token), transfer == nil, pendingStatus == nil, let directory else { return false }
        do {
            transfer = try BLEAudioRecording(directory: directory)
            sender = central
            lastReportedFrames = 0
            message = "手表已连接 · 等待音频"
            send(.ready, frames: 0, to: central)
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(25))
                if !Task.isCancelled { self?.fail("蓝牙录音超时") }
            }
            return true
        } catch { message = error.localizedDescription; return false }
    }

    private func receive(_ data: Data, into transfer: BLEAudioRecording, from central: CBCentral) throws {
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
            recording = transfer.file
            let result = transfer.metrics
            message = "蓝牙已收齐 \(result.frames) 帧 · 缺帧 0 · 停录时已收到 \(result.framesAtStop ?? 0) 帧\n最大收包间隔 \(result.maxPacketGapMS) ms · 积压峰值 \(result.watchPeakQueueFrames ?? 0) 帧"
            clearTransfer()
            send(.complete, frames: result.frames, to: central)
        default: throw ProtocolFailure(400, "蓝牙音频消息顺序无效")
        }
    }

    private func clearTransfer() {
        timeout?.cancel()
        timeout = nil
        transfer = nil
        sender = nil
    }

    private func fail(_ error: String, notifyWatch: Bool = true) {
        guard let transfer else { return }
        transfer.fail(error)
        if transfer.metrics.frames > 0 { recording = transfer.file }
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

struct BLEExperimentView: View {
    let root: URL
    @ObservedObject var receiver: BLEAudioReceiver

    var body: some View {
        DisclosureGroup("蓝牙直连实验") {
            VStack(alignment: .leading, spacing: 8) {
                Text(receiver.message)
                HStack {
                    Button(receiver.active ? "停止蓝牙接收" : "开启蓝牙接收") {
                        if receiver.active { receiver.stop() }
                        else { receiver.start(root: root) }
                    }
                    if let recording = receiver.recording {
                        Button("回放蓝牙录音") { NSWorkspace.shared.open(recording) }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
