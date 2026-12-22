import AuMicCore
import CoreAudio
import Foundation

struct MicrophoneRoute: Hashable, Sendable {
    let input: String
    let output: String
    static let gold = MicrophoneRoute(input: "com.aumic.lab.duplex.v1", output: "com.aumic.lab.duplex.v1")
    static let blackHole = MicrophoneRoute(input: InputDevices.inputUID, output: InputDevices.sendUID)
    static let preference = "AuMicVirtualMicrophone"

    var name: String {
        if self == .gold { return "GoldMic" }
        if self == .blackHole { return "BlackHole" }
        return "自定义"
    }
    static func choices(configured: Self) -> [Self] {
        var options: [Self] = [.gold, .blackHole]
        if !options.contains(configured) { options.append(configured) }
        return options
    }
    static func initial(configured: Self, saved: String?) -> Self {
        choices(configured: configured).first { $0.name == saved } ?? configured
    }

    func validate() throws {
        let id = try InputDevices.virtual(input, scope: kAudioObjectPropertyScopeInput)
        _ = try InputDevices.virtual(output, scope: kAudioObjectPropertyScopeOutput)
        if self == .gold {
            var address = InputDevices.address(kAudioDevicePropertyDeviceCanBeDefaultDevice)
            address.mScope = kAudioObjectPropertyScopeInput
            var allowed: UInt32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: allowed))
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &allowed) == noErr, allowed != 0 else {
                throw ProtocolFailure(503, "请安装支持系统输入的 GoldMic 新版")
            }
        }
    }
}

extension InputMode {
    /// Only when leaving Watch mode. Switching routes and rolling back a failed
    /// prepare must still restore the exact device saved in the journal.
    func restoreAfterWatchMode(generation: UUID? = nil) throws {
        try restore(generation: generation, fallback: { error in
            error is InputDevices.Offline ? "BuiltInMicrophoneDevice" : nil
        }) { saved in
            if saved == MicrophoneRoute.gold.input || saved == MicrophoneRoute.blackHole.input {
                return "BuiltInMicrophoneDevice"
            }
            return saved
        }
    }
}
