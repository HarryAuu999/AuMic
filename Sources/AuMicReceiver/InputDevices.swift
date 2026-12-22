import CoreAudio
import AuMicCore
import Foundation

enum InputDevices {
    static let inputUID = "BlackHole2ch_UID"
    static let sendUID = "BlackHole2ch_UID"
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
    static func resolve(_ uid: String) throws -> AudioDeviceID {
        var key = address(kAudioHardwarePropertyTranslateUIDToDevice)
        let value = uid as CFString
        var qualifier = Unmanaged.passUnretained(value)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout.size(ofValue: id))
        let status = withExtendedLifetime(value) {
            AudioObjectGetPropertyData(system, &key, UInt32(MemoryLayout.size(ofValue: qualifier)), &qualifier, &size, &id)
        }
        guard status == noErr, id != 0 else {
            throw ProtocolFailure(503, "麦克风已离线。请连接设备，或手动选择可用输入，再退出模式。")
        }
        return id
    }
    static func virtual(_ uid: String, scope: AudioObjectPropertyScope) throws -> AudioDeviceID {
        let id = try resolve(uid)
        var property = address(kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        var bytes = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &bytes, &transport) == noErr,
              transport == kAudioDeviceTransportTypeVirtual else {
            throw ProtocolFailure(400, "请为 AuMic 选择虚拟音频设备")
        }
        property = address(kAudioDevicePropertyStreams)
        property.mScope = scope
        guard AudioObjectGetPropertyDataSize(id, &property, 0, nil, &bytes) == noErr, bytes > 0 else {
            throw ProtocolFailure(400, "虚拟音频设备不支持指定的输入或输出方向")
        }
        return id
    }
    static func current() throws -> String {
        var key = address(kAudioHardwarePropertyDefaultInputDevice)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout.size(ofValue: id))
        guard AudioObjectGetPropertyData(system, &key, 0, nil, &size, &id) == noErr else { throw ProtocolFailure(503, "无法读取当前输入") }
        key = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout.size(ofValue: uid))
        guard AudioObjectGetPropertyData(id, &key, 0, nil, &size, &uid) == noErr, let uid else { throw ProtocolFailure(503, "无法读取输入标识") }
        return uid.takeRetainedValue() as String
    }
    static func displayName(_ uid: String, lookup: (String) -> String? = systemName) -> String {
        switch uid {
        case inputUID: return "BlackHole 2ch"
        case MicrophoneRoute.gold.input: return "GoldMic"
        case "BuiltInMicrophoneDevice": return "Mac 内置麦克风"
        case "", "未知": return "暂时无法识别麦克风"
        default:
            guard let name = lookup(uid)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, name != uid,
                  name.range(of: #"(?i)^(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}"#, options: .regularExpression) == nil
            else { return "外接麦克风" }
            return name
        }
    }
    private static func systemName(_ uid: String) -> String? {
        guard let device = try? resolve(uid) else { return nil }
        var key = address(kAudioObjectPropertyName)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(device, &key, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
    struct Offline: LocalizedError {
        var errorDescription: String? { "麦克风已离线" }
    }
    static func select(_ uid: String) throws {
        var id: AudioDeviceID
        do { id = try resolve(uid) } catch { throw Offline() }
        var key = address(kAudioHardwarePropertyDefaultInputDevice)
        guard AudioObjectSetPropertyData(system, &key, 0, nil, UInt32(MemoryLayout.size(ofValue: id)), &id) == noErr else { throw ProtocolFailure(503, "系统未接受输入切换") }
    }
}


/// Keeps the liveness subscription attached to the current instance of the selected output.
final class OutputDeviceObserver {
    private struct Listener {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
        let queue: DispatchQueue
        let block: AudioObjectPropertyListenerBlock

        init?(object: AudioObjectID, selector: AudioObjectPropertySelector, queue: DispatchQueue,
              block: @escaping AudioObjectPropertyListenerBlock) {
            var key = InputDevices.address(selector)
            guard AudioObjectAddPropertyListenerBlock(object, &key, queue, block) == noErr else { return nil }
            self.object = object
            self.selector = selector
            self.queue = queue
            self.block = block
        }
        func remove() {
            var key = InputDevices.address(selector)
            AudioObjectRemovePropertyListenerBlock(object, &key, queue, block)
        }
    }

    private let uid: String
    private let queue: DispatchQueue
    private let changed: (Bool) -> Void
    private var devices: Listener?
    private var alive: Listener?

    init(uid: String, queue: DispatchQueue, changed: @escaping (Bool) -> Void) {
        self.uid = uid
        self.queue = queue
        self.changed = changed
        devices = Listener(object: InputDevices.system, selector: kAudioHardwarePropertyDevices, queue: queue) {
            [weak self] _, _ in self?.refresh()
        }
        refresh()
    }

    private func refresh() {
        let id = try? InputDevices.resolve(uid)
        if alive?.object != id {
            alive?.remove()
            alive = id.flatMap { device in
                Listener(object: device, selector: kAudioDevicePropertyDeviceIsAlive, queue: queue) {
                    [weak self] _, _ in self?.refresh()
                }
            }
        }
        guard let id else { changed(false); return }
        var key = InputDevices.address(kAudioDevicePropertyDeviceIsAlive)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        let read = AudioObjectGetPropertyData(id, &key, 0, nil, &size, &value)
        // When liveness is unavailable, the receiver still validates the bound output.
        changed(read != noErr || value != 0)
    }

    deinit {
        devices?.remove()
        alive?.remove()
    }
}
