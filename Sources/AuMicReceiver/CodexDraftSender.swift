import AppKit
import ApplicationServices
import OSLog

/// Search from the current editor so chat history and other windows are outside the target.
enum CodexDraftSender {
    enum Result: String {
        case pressed, notFrontmost, noPermission, noEditor, noButton, ambiguous, disabled
        case searchLimit, targetChanged, unsupported, unconfirmed
    }

    private static let log = Logger(subsystem: "com.harry.aumic.mac", category: "DraftSend")
    private static let labels: Set<String> = ["send", "send message", "发送", "发送消息", "傳送", "傳送訊息"]

    @MainActor static func press(expiresAt: Date, isCurrent: () -> Bool) -> Result {
        let result = pressFrontmostComposer(expiresAt: expiresAt, isCurrent: isCurrent)
        log.notice("Watch draft send result=\(result.rawValue, privacy: .public)")
        return result
    }

    @MainActor private static func pressFrontmostComposer(expiresAt: Date, isCurrent: () -> Bool) -> Result {
        guard let target = NSWorkspace.shared.frontmostApplication, target.bundleIdentifier == "com.openai.codex"
        else { return .notFrontmost }
        guard AXIsProcessTrusted() else { return .noPermission }
        let app = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let window = element(app, kAXFocusedWindowAttribute),
              (value(window, kAXModalAttribute) as? Bool) != true else { return .noEditor }
        guard let editor = element(app, kAXFocusedUIElementAttribute), isEditor(editor) else { return .noEditor }

        let candidate: AXUIElement
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
        switch DraftButtonSearch.find(from: editor, deadline: deadline, parent: { element($0, kAXParentAttribute) },
                                     children: children, isCandidate: isSendButton, isOtherEditor: isEditor,
                                     isBoundary: { item in
            let role = value(item, kAXRoleAttribute) as? String
            return CFEqual(item, window) || role == "AXWebArea" || role == kAXWindowRole ||
                role == kAXSheetRole
        }) {
        case .found(let button): candidate = button
        case .missing: return .noButton
        case .ambiguous: return .ambiguous
        case .limit: return .searchLimit
        }
        guard (value(candidate, kAXEnabledAttribute) as? Bool) == true else { return .disabled }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(candidate, &actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true else { return .unsupported }
        guard isCurrent(), let currentWindow = element(app, kAXFocusedWindowAttribute), CFEqual(window, currentWindow),
              let currentEditor = element(app, kAXFocusedUIElementAttribute), CFEqual(editor, currentEditor),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier,
              !Task.isCancelled, Date.now < expiresAt else { return .targetChanged }

        switch AXUIElementPerformAction(candidate, kAXPressAction as CFString) {
        case .success: return .pressed
        case .cannotComplete: return .unconfirmed
        default: return .unsupported
        }
    }

    private static func isEditor(_ item: AXUIElement) -> Bool {
        let role = value(item, kAXRoleAttribute) as? String
        let subrole = value(item, kAXSubroleAttribute) as? String
        if role == kAXTextAreaRole { return true }
        guard role == kAXTextFieldRole || role == kAXGroupRole, subrole != kAXSearchFieldSubrole else { return false }
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(item, kAXSelectedTextRangeAttribute as CFString, &settable) == .success &&
            settable.boolValue
    }

    private static func isSendButton(_ item: AXUIElement) -> Bool {
        guard (value(item, kAXRoleAttribute) as? String) == kAXButtonRole else { return false }
        return [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute].contains { attribute in
            guard let name = value(item, attribute) as? String else { return false }
            return labels.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }

    private static func children(_ item: AXUIElement) -> [AXUIElement] {
        value(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    private static func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let result = value(parent, attribute), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(result, to: AXUIElement.self)
    }
}

enum DraftButtonSearch<Node: Hashable> {
    case found(Node), missing, ambiguous, limit

    static func find(from editor: Node, deadline: ContinuousClock.Instant,
                     parent: (Node) -> Node?, children: (Node) -> [Node],
                     isCandidate: (Node) -> Bool, isOtherEditor: (Node) -> Bool,
                     isBoundary: (Node) -> Bool) -> Self {
        var branch = editor
        var visited: Set<Node> = [editor]
        // Inspect siblings at each level, without rereading the entire subtree.
        for _ in 0..<8 {
            guard let group = parent(branch), !isBoundary(group), visited.insert(group).inserted else { break }
            var pending = Array(children(group).reversed())
            var candidate: Node?
            while let node = pending.popLast() {
                guard visited.insert(node).inserted else { continue }
                guard visited.count <= 250, ContinuousClock.now < deadline else { return .limit }
                if isBoundary(node) { continue }
                if isOtherEditor(node) { return .ambiguous }
                if isCandidate(node) {
                    guard candidate == nil else { return .ambiguous }
                    candidate = node
                }
                pending.append(contentsOf: children(node).reversed())
            }
            if let candidate { return .found(candidate) }
            branch = group
        }
        return .missing
    }
}
