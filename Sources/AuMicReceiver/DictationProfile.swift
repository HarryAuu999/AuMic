import AppKit
import AuMicCore

struct DictationKey: Codable, Equatable, Sendable {
    let code: UInt16
    let modifiers: UInt64
    static let letters = [0:"A",1:"S",2:"D",3:"F",4:"H",5:"G",6:"Z",7:"X",8:"C",9:"V",11:"B",12:"Q",13:"W",14:"E",15:"R",16:"Y",17:"T",31:"O",32:"U",34:"I",35:"P",37:"L",38:"J",40:"K",45:"N",46:"M"]
    static let globe = Self(code: 63, modifiers: 0)
    static let mask: NSEvent.ModifierFlags = [.control,.option,.shift,.command]
    var valid: Bool {
        let m = NSEvent.ModifierFlags(rawValue: UInt(modifiers))
        if code == 12 && m.contains(.command) { return false } // Never replay Quit or Log Out.
        return self == .globe || (Self.letters[Int(code)] != nil && m.isSubset(of: Self.mask)
            && !m.intersection([.control,.option,.command]).isEmpty && m != .command)
    }
    var label: String {
        if self == .globe { return "Fn" }
        let m = NSEvent.ModifierFlags(rawValue: UInt(modifiers))
        let flags: [(NSEvent.ModifierFlags,String)] = [(.control,"⌃"),(.option,"⌥"),(.shift,"⇧"),(.command,"⌘")]
        return flags.filter { m.contains($0.0) }.map(\.1).joined() + (Self.letters[Int(code)] ?? "?")
    }
    func events() throws -> (CGEvent,CGEvent) {
        guard valid else { throw ProtocolFailure(400,"请重新设置听写快捷键") }
        if self == .globe { return try DictationShortcut.keyPair(globe: true) }
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        else { throw ProtocolFailure(500,"无法创建快捷键事件") }
        down.flags = CGEventFlags(rawValue: modifiers)
        up.flags = down.flags
        return (down,up)
    }
}

struct DictationProfile: Codable, Equatable, Sendable {
    enum Scope: String, Codable { case foreground, global }
    var bundle: String
    var name: String
    var id: String? = nil
    var application: String? = nil
    var hold: Bool? = nil
    var identity: String { id ?? "app:" + bundle }
    var appTitle: String { application ?? name }
    var method: String { hold == true ? "长按说话" : "点按说话/停止" }
    static func presets(option: String = "⇧⌘D", focus: Bool = true) -> [Self] {
        [Self(bundle: DictationTarget.codex.bundle, name: "Codex 听写", id: "Codex", application: "Codex",
              scope: .foreground, activate: focus, key: (try? DictationTarget.codex.key(option)) ?? .init(code: 2, modifiers: 0)),
         Self(bundle: DictationTarget.chatterfly.bundle, name: "Chatterfly", id: "Chatterfly", application: "Chatterfly",
              hold: true, scope: .global, activate: false, key: .globe)]
    }
    static func choices(_ saved: [Self], option: String, focus: Bool, legacy: Bool) -> [Self] {
        var base = presets(option: option, focus: focus)
        if legacy { base[1].hold = false }
        return base.map { entry in saved.first { $0.identity == entry.identity } ?? entry } +
            saved.filter { p in !base.contains { $0.identity == p.identity } }
    }
    var scope: Scope
    var activate: Bool
    var key: DictationKey
    var valid: Bool {
        !bundle.isEmpty && !name.isEmpty && bundle != "com.harry.aumic.mac" && key.valid
            && !(scope == .foreground && key == .globe)
    }
    static let storage = "DictationProfiles.v1"
    static func list(_ data: Data) -> [Self] {
        let items = (try? JSONDecoder().decode([Self].self, from: data)) ?? []
        var seen = Set<String>()
        return items.filter { $0.valid && seen.insert($0.identity).inserted }.map { item in
            guard item.id == "Codex", item.name == "Codex 聊天" else { return item }
            var updated = item
            updated.name = "Codex 听写"
            return updated
        }
    }
}

enum DictationTarget: Equatable, Sendable {
    case codex, chatterfly, custom(DictationProfile)
    var bundle: String {
        switch self {
        case .codex: "com.openai.codex"
        case .chatterfly: "com.tencent.inputmethod.chatterfly"
        case .custom(let p): p.bundle
        }
    }
    var name: String {
        switch self {
        case .codex: "Codex"
        case .chatterfly: "Chatterfly"
        case .custom(let p): p.name
        }
    }
    var rawValue: String {
        if case .custom(let p) = self { return p.identity }
        return name
    }
    var holdsKey: Bool {
        if case .custom(let p) = self { return p.hold == true }
        return false
    }
    var global: Bool {
        if case .custom(let p) = self { return p.scope == .global }
        return self == .chatterfly
    }
    static func resolve(_ value: String, profiles: [DictationProfile]) -> Self? {
        (profiles.map(Self.custom) + [Self.codex,.chatterfly]).first { $0.rawValue == value }
    }
    func key(_ option: String) throws -> DictationKey {
        switch self {
        case .custom(let p):
            guard p.valid else { throw ProtocolFailure(400,"听写设置无效") }
            return p.key
        case .chatterfly: return .globe
        case .codex:
            guard ["⇧⌘D","⌃⌥D"].contains(option) else { throw ProtocolFailure(400,"请检查 Codex 快捷键") }
            let m: NSEvent.ModifierFlags = option == "⌃⌥D" ? [.control,.option] : [.shift,.command]
            return .init(code: 2, modifiers: UInt64(m.rawValue))
        }
    }
}
