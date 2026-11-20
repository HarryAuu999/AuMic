import AppKit
@preconcurrency import ApplicationServices
import CoreAudio
import AuMicCore

/// Product adapter. Never invoked by tests or at startup; only a user-armed Watch session.
/// Does not inspect the target UI, activate it, retry, or submit text.
enum DictationShortcut {
    @MainActor static func requestPermission() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    static var trusted: Bool { AXIsProcessTrusted() }
    static func postToggle(option: String) throws {
        try DispatchQueue.main.sync {
            guard AXIsProcessTrusted() else { throw ProtocolFailure(403, "请在系统设置中允许AuMic辅助功能权限") }
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.openai.codex" else {
                throw ProtocolFailure(409, "Codex不在前台；未发送快捷键")
            }
            // Foreground app does NOT prove composer focus; the user must establish that precondition.
            guard try InputDevices.current() == InputDevices.inputUID else { throw ProtocolFailure(409, "默认输入已改变，请检查输入设备") }
            let flags: CGEventFlags = option == "⌃⌥D" ? [.maskControl, .maskAlternate] : [.maskShift, .maskCommand]
            guard let source = CGEventSource(stateID: .privateState),
                  let down = CGEvent(keyboardEventSource: source, virtualKey: 2, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 2, keyDown: false) else { throw ProtocolFailure(500, "无法创建快捷键事件") }
            down.flags = flags; up.flags = flags
            down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        }
    }
}
