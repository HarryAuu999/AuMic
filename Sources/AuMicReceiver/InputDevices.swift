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
            throw ProtocolFailure(503, "设备离线（\(uid)）。请连接设备，或手动选择可用输入，再退出模式。")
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
    static func select(_ uid: String) throws {
        var id = try resolve(uid)
        var key = address(kAudioHardwarePropertyDefaultInputDevice)
        guard AudioObjectSetPropertyData(system, &key, 0, nil, UInt32(MemoryLayout.size(ofValue: id)), &id) == noErr else { throw ProtocolFailure(503, "系统未接受输入切换") }
    }
}
