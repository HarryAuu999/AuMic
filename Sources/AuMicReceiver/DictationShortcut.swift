import AppKit
import CoreGraphics
import CoreAudio
import Darwin
import AuMicCore
import OSLog

/// Product adapter. Sends keys only for a Watch recording.
/// Optional activation preserves the running app’s native key window and responder.
@MainActor final class HeldShortcut {
    private var release: (() -> Void)?
    func begin(down: () -> Void, up: @escaping () -> Void) throws {
        guard release == nil else { throw ProtocolFailure(409, "上次快捷键尚未松开") }
        release = up
        down()
    }
    func finish() {
        let up = release
        release = nil
        up?()
    }
}

enum DictationShortcut {
    @MainActor static let held = HeldShortcut()
    @MainActor private static func send(_ app: DictationTarget, option: String) throws {
        let (down, up) = try app.key(option).events()
        if app.holdsKey {
            try held.begin(down: { down.post(tap: .cghidEventTap) }, up: { up.post(tap: .cghidEventTap) })
        } else {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
    enum Phase: String { case start, stop }
    private static let log = Logger(subsystem: "com.harry.aumic.mac", category: "DictationShortcut")
    @MainActor static func requestPermission() {
        _ = CGRequestPostEventAccess()
    }
    static var trusted: Bool { CGPreflightPostEventAccess() }
    @MainActor static func activateExistingTarget(_ app: DictationTarget) async throws {
        try Task.checkCancellation()
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle)
        guard apps.count == 1, let target = apps.first, !target.isTerminated else {
            throw ProtocolFailure(409, "请先打开\(app.name)")
        }
        guard !app.global else { return }
        let workspace = NSWorkspace.shared
        if workspace.frontmostApplication?.processIdentifier == target.processIdentifier { return }
        // Background activation may be refused. Ask Launch Services to foreground
        // the existing bundle, then verify the same process before allowing any key.
        if !target.activate(options: []) {
            guard !target.isTerminated, let url = target.bundleURL else {
                throw ProtocolFailure(409, "请先打开\(app.name)")
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.createsNewApplicationInstance = false
            config.allowsRunningApplicationSubstitution = false
            try Task.checkCancellation()
            let opened = try await workspace.openApplication(at: url, configuration: config)
            guard opened.processIdentifier == target.processIdentifier else {
                throw ProtocolFailure(409, "\(app.name) 已重新启动，请检查窗口后重试")
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        repeat {
            try Task.checkCancellation()
            if !target.isTerminated, workspace.frontmostApplication?.processIdentifier == target.processIdentifier { return }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        throw ProtocolFailure(409, "\(app.name) 未到前台，请检查窗口后重试")
    }
    @MainActor static func postToggle(option: String, phase: Phase, inputUID: String,
                                      startedTarget: pid_t? = nil, app: DictationTarget = .codex) throws -> pid_t {
        if phase == .stop && app.holdsKey { held.finish(); return startedTarget ?? 0 }
        try Task.checkCancellation()
        guard CGPreflightPostEventAccess() else { throw ProtocolFailure(403, "请在系统设置中允许AuMic辅助功能权限") }
        if app.global {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle).filter { !$0.isTerminated }
            guard apps.count == 1, let process = apps.first, phase == .start || process.processIdentifier == startedTarget else {
                throw ProtocolFailure(409, "请检查 \(app.name) 是否已启动或重开")
            }
            if phase == .start, try InputDevices.current() != inputUID {
                throw ProtocolFailure(409, "默认输入已改变")
            }
            try send(app, option: option)
            return process.processIdentifier
        }
        guard let target = NSWorkspace.shared.frontmostApplication, target.bundleIdentifier == app.bundle else {
            throw ProtocolFailure(409, "\(app.name) 不在前台，未发送快捷键")
        }
        try checkTarget(phase: phase, frontmost: target.processIdentifier, startedTarget: startedTarget)
        // Foreground app does NOT prove composer focus; the user must establish that precondition.
        if phase == .start, try InputDevices.current() != inputUID {
            throw ProtocolFailure(409, "默认输入已改变，请检查输入设备")
        }
        try send(app, option: option)
        let uptimeNS = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        log.info("Dictation shortcut phase=\(phase.rawValue, privacy: .public) uptimeNs=\(uptimeNS, privacy: .public) pid=\(target.processIdentifier)")
        return target.processIdentifier
    }
    // Fn is a modifier. Return is an ordinary key with no modifiers.
    static func keyPair(globe: Bool) throws -> (CGEvent, CGEvent) {
        let code: CGKeyCode = globe ? 63 : 36
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        else { throw ProtocolFailure(500, "无法创建按键") }
        if globe { down.type = .flagsChanged; up.type = .flagsChanged }
        down.flags = globe ? .maskSecondaryFn : []
        up.flags = []
        return (down, up)
    }
    static func pressReturn() -> Bool {
        guard trusted, let pair = try? keyPair(globe: false) else { return false }
        pair.0.post(tap: .cghidEventTap)
        pair.1.post(tap: .cghidEventTap)
        return true
    }
    static func checkTarget(phase: Phase, frontmost: pid_t, startedTarget: pid_t?) throws {
        if phase == .stop, startedTarget != frontmost {
            throw ProtocolFailure(409, "听写应用已重开或前台实例已更换，请确认听写状态")
        }
    }
}
