import AppKit
import CoreGraphics
import CoreAudio
import AuMicCore
import OSLog

/// Product adapter. Never invoked by tests or at startup; only a user-armed Watch session.
/// Optional activation preserves the running app’s native key window and responder.
enum DictationShortcut {
    private static let log = Logger(subsystem: "com.harry.aumic.mac", category: "DictationShortcut")
    @MainActor static func requestPermission() {
        _ = CGRequestPostEventAccess()
    }
    static var trusted: Bool { CGPreflightPostEventAccess() }
    // Called on the serial receiver queue. Keep the main run loop free while macOS changes focus.
    static func activateExistingTarget() throws {
        let pid: pid_t = try DispatchQueue.main.sync {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
            guard apps.count == 1, let target = apps.first, !target.isTerminated else {
                throw ProtocolFailure(409, "请先打开要听写的 Codex 对话")
            }
            if !target.isActive, !target.activate(options: []) {
                throw ProtocolFailure(409, "系统未接受切回 Codex 的请求")
            }
            return target.processIdentifier
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        repeat {
            if DispatchQueue.main.sync(execute: { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }) { return }
            Thread.sleep(forTimeInterval: 0.025)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw ProtocolFailure(409, "Codex 未到前台，请检查窗口后重试")
    }
    static func postToggle(option: String) throws {
        try DispatchQueue.main.sync {
            guard CGPreflightPostEventAccess() else { throw ProtocolFailure(403, "请在系统设置中允许AuMic辅助功能权限") }
            guard let target = NSWorkspace.shared.frontmostApplication, target.bundleIdentifier == "com.openai.codex" else {
                throw ProtocolFailure(409, "Codex不在前台；未发送快捷键")
            }
            // Foreground app does NOT prove composer focus; the user must establish that precondition.
            guard try InputDevices.current() == InputDevices.inputUID else { throw ProtocolFailure(409, "默认输入已改变，请检查输入设备") }
            let flags: CGEventFlags = option == "⌃⌥D" ? [.maskControl, .maskAlternate] : [.maskShift, .maskCommand]
            guard let source = CGEventSource(stateID: .privateState),
                  let down = CGEvent(keyboardEventSource: source, virtualKey: 2, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 2, keyDown: false) else { throw ProtocolFailure(500, "无法创建快捷键事件") }
            down.flags = flags; up.flags = flags
            // Match the keyboard event route verified with the Codex composer in M2.5.
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            log.info("Posted \(option, privacy: .public) through the system keyboard stream; Codex pid=\(target.processIdentifier)")
        }
    }
}
