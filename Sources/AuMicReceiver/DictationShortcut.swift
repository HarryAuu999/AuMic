import AppKit
import CoreGraphics
import CoreAudio
import Darwin
import AuMicCore
import OSLog

/// Product adapter. Sends keys only for a Watch recording.
/// Optional activation preserves the running app’s native key window and responder.
enum DictationShortcut {
    enum Phase: String { case start, stop }
    private static let log = Logger(subsystem: "com.harry.aumic.mac", category: "DictationShortcut")
    @MainActor static func requestPermission() {
        _ = CGRequestPostEventAccess()
    }
    static var trusted: Bool { CGPreflightPostEventAccess() }
    @MainActor static func activateExistingTarget() async throws {
        try Task.checkCancellation()
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
        guard apps.count == 1, let target = apps.first, !target.isTerminated else {
            throw ProtocolFailure(409, "请先打开要听写的 Codex 对话")
        }
        if !target.isActive, !target.activate(options: []) {
            throw ProtocolFailure(409, "系统未接受切回 Codex 的请求")
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        repeat {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier { return }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        throw ProtocolFailure(409, "Codex 未到前台，请检查窗口后重试")
    }
    @MainActor static func postToggle(option: String, phase: Phase, inputUID: String,
                                      startedTarget: pid_t? = nil) throws -> pid_t {
        try Task.checkCancellation()
        guard CGPreflightPostEventAccess() else { throw ProtocolFailure(403, "请在系统设置中允许AuMic辅助功能权限") }
        guard let target = NSWorkspace.shared.frontmostApplication, target.bundleIdentifier == "com.openai.codex" else {
            throw ProtocolFailure(409, "Codex不在前台；未发送快捷键")
        }
        try checkTarget(phase: phase, frontmost: target.processIdentifier, startedTarget: startedTarget)
        // Foreground app does NOT prove composer focus; the user must establish that precondition.
        if phase == .start, try InputDevices.current() != inputUID {
            throw ProtocolFailure(409, "默认输入已改变，请检查输入设备")
        }
        let flags: CGEventFlags = option == "⌃⌥D" ? [.maskControl, .maskAlternate] : [.maskShift, .maskCommand]
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 2, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 2, keyDown: false) else { throw ProtocolFailure(500, "无法创建快捷键事件") }
        down.flags = flags; up.flags = flags
        // Match the keyboard event route verified with the Codex composer in M2.5.
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        let uptimeNS = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        log.info("Dictation shortcut phase=\(phase.rawValue, privacy: .public) uptimeNs=\(uptimeNS, privacy: .public) pid=\(target.processIdentifier)")
        return target.processIdentifier
    }
    static func checkTarget(phase: Phase, frontmost: pid_t, startedTarget: pid_t?) throws {
        if phase == .stop, startedTarget != frontmost {
            throw ProtocolFailure(409, "Codex 已重开或前台实例已更换，请确认听写状态")
        }
    }
}
