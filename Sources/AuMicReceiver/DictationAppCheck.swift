import AppKit

/// A user action on the Mac may launch an application. A recording request never does.
@MainActor struct DictationAppCheck {
    enum Intent {
        case enable, change, reopen
        var button: String {
            switch self {
            case .enable: "启动并开启手表收音"
            case .change: "启动并切换听写应用"
            case .reopen: "重新启动"
            }
        }
    }

    nonisolated static func isRunning(_ bundle: String) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            .contains { !$0.isTerminated && $0.isFinishedLaunching }
    }
    var running: (String) -> Bool = Self.isRunning
    var confirm: (String, Intent) -> Bool = { name, intent in
        let alert = NSAlert()
        alert.messageText = intent == .reopen ? "\(name) 已退出" : "\(name) 尚未启动"
        alert.informativeText = "需要运行 \(name) 才能使用手表控制听写。"
        alert.addButton(withTitle: intent.button)
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
    var launch: (String) async throws -> Void = { bundle in
        let workspace = NSWorkspace.shared
        var candidates = workspace.urlsForApplications(withBundleIdentifier: bundle)
        if bundle == DictationTarget.chatterfly.bundle {
            candidates.append(URL(fileURLWithPath: "/Library/Input Methods/Chatterfly.app"))
        }
        guard let url = candidates.first(where: { Bundle(url: $0)?.bundleIdentifier == bundle }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.createsNewApplicationInstance = false
        config.allowsRunningApplicationSubstitution = false
        let app = try await workspace.openApplication(at: url, configuration: config)
        guard app.bundleIdentifier == bundle else { throw CocoaError(.executableLoad) }
    }

    func allow(_ target: DictationTarget?, for intent: Intent) async throws -> Bool {
        guard let target, !running(target.bundle) else { return true }
        let name: String
        if case .custom(let profile) = target { name = profile.appTitle }
        else { name = target.name }
        guard confirm(name, intent) else { return false }
        if !running(target.bundle) { try await launch(target.bundle) }
        guard running(target.bundle) else { throw CocoaError(.executableLoad) }
        return true
    }
}
