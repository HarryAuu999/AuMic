import SwiftUI
import AppKit
import UniformTypeIdentifiers

// First responder only. No global event tap, hotkey registration or persistent monitor.
private struct KeyCapture: NSViewRepresentable {
    let receive: (DictationKey?) -> Void
    final class Field: NSView {
        var receive: ((DictationKey?) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self, event.type == .keyDown else { return false }
            keyDown(with: event)
            return true
        }
        override func keyDown(with event: NSEvent) {
            guard !event.isARepeat else { return }
            if event.keyCode == 53 { receive?(nil); return }
            if event.modifierFlags.contains(.function) { receive?(nil); return }
            let modifiers = event.modifierFlags.intersection(DictationKey.mask)
            receive?(.init(code: event.keyCode, modifiers: UInt64(modifiers.rawValue)))
        }
    }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.receive = receive
        return field
    }
    func updateNSView(_ view: Field, context: Context) { view.receive = receive }
}

struct MethodTag: View {
    let profile: DictationProfile
    var compact = false
    var body: some View {
        let hold = profile.hold == true
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 1.5).fill(hold ? Color(red: 0.88, green: 0.39, blue: 0.62) : Color(red: 0.55, green: 0.36, blue: 0.84))
                .frame(width: 7, height: 7).accessibilityHidden(true)
            Text(compact && !hold ? "点按启停" : profile.method)
                .font(.system(size: 12))
                .foregroundStyle(Color(red: 0.33, green: 0.38, blue: 0.45))
        }.fixedSize()
    }
}

struct ProfilePicker: View {
    let profiles: [DictationProfile]
    let active: String?
    let choose: (String?) -> Void
    var compact = false
    @State private var open = false

    var body: some View {
        let selected = profiles.first { $0.identity == active }
        Button { open.toggle() } label: {
            HStack(spacing: 10) {
                Text(selected?.name ?? "手动供音")
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let selected { MethodTag(profile: selected, compact: compact) }
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 13))
            .padding(.leading, 12).padding(.trailing, 10)
            .frame(width: compact ? 186 : 240, height: 32)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(red: 220/255, green: 226/255, blue: 236/255)))
            .contentShape(Rectangle())
            .help(selected?.name ?? "手动供音")
        }.buttonStyle(.plain).popover(isPresented: $open) {
            ProfileOptions(profiles: profiles, active: active) { id in
                open = false
                choose(id)
            }
        }
    }
}

struct ProfileOptions: View {
    let profiles: [DictationProfile]
    let active: String?
    let choose: (String?) -> Void

    private func row(_ profile: DictationProfile?) -> some View {
        let selected = active == profile?.identity
        return Button { choose(profile?.identity) } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.blue).frame(width: 14).opacity(selected ? 1 : 0)
                Text(profile?.name ?? "手动供音").lineLimit(2).truncationMode(.middle)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if let profile { MethodTag(profile: profile) }
            }
            .padding(.horizontal, 10).frame(minHeight: 38)
            .background(selected ? Color(red: 0.93, green: 0.96, blue: 1) : .white, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(profile?.name ?? "手动供音")
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(profiles, id: \.identity) { p in row(p).id(p.identity) }
                    Divider().padding(.vertical, 3)
                    row(nil)
                }.padding(6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: 296, height: min(240, CGFloat(profiles.count + 1) * 40 + 19))
            .onAppear { if let active { reader.scrollTo(active, anchor: .center) } }
        }
        .font(.system(size: 13))
        .foregroundStyle(Color(red: 32/255, green: 38/255, blue: 51/255))
        .background(Color.white.ignoresSafeArea())
        .environment(\.colorScheme, .light)
    }
}

struct DictationProfileEditor: View {
    let profiles: [DictationProfile]
    let active: String?
    let choose: (String?) -> Void
    let save: (DictationProfile, Bool, @escaping () -> Void) -> Void
    var locked = false
    let done: () -> Void
    // Keep the binding alive while SwiftUI tears down controls on Save, Cancel or Back.
    @State private var draft = DictationProfile(bundle: "", name: "", scope: .global, activate: false, key: .globe)
    @State private var editing = false
    @State private var adding = false
    @State private var capturing = false
    @State private var error = ""
    @State private var appName = ""
    private func edit(_ p: DictationProfile?) {
        editing = true
        adding = p == nil
        draft = p ?? DictationProfile(bundle: "", name: "", id: UUID().uuidString, scope: .global, activate: false, key: .init(code: 0, modifiers: 0))
        if let p {
            draft.id = p.identity
            draft.application = p.appTitle
        }
        appName = p?.appTitle ?? ""
        capturing = false
        error = ""
    }
    private func bind(_ url: URL) {
        guard let id = Bundle(url: url)?.bundleIdentifier, !id.isEmpty, id != "com.harry.aumic.mac" else {
            error = "请选择其他可识别的 Mac 应用。"; return
        }
        let title = url.deletingPathExtension().lastPathComponent
        if draft.name.isEmpty { draft.name = title }
        draft.bundle = id
        draft.application = title
        appName = title
        error = ""
    }
    private func chooseApplication() {
        capturing = false
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { bind(url) }
    }
    private func commit() {
        if appName != draft.application {
            let name = appName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains("/") else { error = "请选择应用"; return }
            let urls = NSWorkspace.shared.runningApplications.compactMap(\.bundleURL) +
                ["/Applications", NSHomeDirectory()+"/Applications", "/System/Applications"].map { URL(fileURLWithPath: $0).appendingPathComponent(name + ".app") }
            let matches = Set(urls.filter { $0.deletingPathExtension().lastPathComponent.lowercased() == name.lowercased() && Bundle(url: $0)?.bundleIdentifier != nil }.map { $0.standardizedFileURL })
            guard matches.count == 1, let url = matches.first else { error = "请点文件夹图标选择应用。"; return }
            bind(url)
            guard draft.application == url.deletingPathExtension().lastPathComponent else { return }
        }
        var p = draft
        p.name = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.name.isEmpty, p.name.count <= 48, p.name.utf8.count <= 160 else {
            error = "请输入配置名称，最多 48 字。"
            focused = .name
            return
        }
        guard p.key.valid else { error = "请先录入快捷键。"; return }
        guard p.valid else { error = "Fn 仅支持全局，请改用组合键或切换到全局。"; return }
        guard !profiles.contains(where: { $0.identity != p.identity && $0.name == p.name }) else { error = "请换一个未使用的配置名称。"; return }
        save(p, adding) { editing = false; capturing = false }
    }
    private enum Field { case app, name }
    @FocusState private var focused: Field?
    @State private var hovered: String?
    @State private var captureID = UUID()

    private func endInput() {
        focused = nil
        capturing = false
        NSApp.keyWindow?.makeFirstResponder(nil)
    }
    private func back() {
        endInput()
        if editing { editing = false } else { done() }
    }

    private var blank: some View {
        Color.white.contentShape(Rectangle()).onTapGesture { endInput() }
    }
    private let line = Color(red: 0.86, green: 0.89, blue: 0.93)
    private let ink = Color(red: 0.12, green: 0.16, blue: 0.22)
    private let quiet = Color(red: 0.33, green: 0.38, blue: 0.45)
    private var rule: some View { line.frame(height: 1) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: back) {
                    Image(systemName: "chevron.left").font(.system(size: 14, weight: .medium))
                        .frame(width: 30, height: 30).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("返回").help("返回")
                Text(editing ? (adding ? "添加配置" : "配置详情") : "听写应用")
                    .font(.system(size: 19, weight: .semibold)).foregroundStyle(ink).allowsHitTesting(false)
                Spacer()
                if !editing {
                    Button { edit(nil) } label: { Label("添加配置", systemImage: "plus") }
                        .controlSize(.large).disabled(locked)
                }
            }.padding(.horizontal, 26).padding(.top, 14).padding(.bottom, 12)
                .background(blank)
            if locked {
                Text("当前无法更改听写配置，仍可浏览或返回。")
                    .foregroundStyle(quiet).padding(.bottom, 8)
            }
            if editing {
                GeometryReader { viewport in
                    ScrollView {
                        editor($draft).disabled(locked)
                            .padding(.horizontal, 26).padding(.vertical, 4)
                            .frame(minHeight: viewport.size.height, alignment: .top)
                            .background(blank)
                    }
                }
                rule.padding(.horizontal, 26)
                VStack(alignment: .leading, spacing: 8) {
                    if !error.isEmpty {
                        Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        if let original = DictationProfile.presets().first(where: { $0.identity == draft.identity }) {
                            Button("恢复默认") { endInput(); edit(original) }
                                .buttonStyle(.link).disabled(locked)
                        }
                        Spacer()
                        Button("取消", action: back)
                        Button(adding ? "添加并使用" : "保存") { endInput(); commit() }
                            .buttonStyle(.borderedProminent).disabled(capturing || locked)
                    }.controlSize(.large)
                }.padding(.horizontal, 26).padding(.vertical, 14).background(blank)
            } else {
                list
                HStack {
                    Spacer()
                    Button("完成", action: done).controlSize(.large).buttonStyle(.borderedProminent)
                }.padding(.horizontal, 26).padding(.vertical, 14)
            }
        }
        .onChange(of: locked) { if locked { endInput() } }
        .onChange(of: focused) { if focused != nil { capturing = false } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            capturing = false
        }
        .onDisappear { capturing = false }
    }

    private var list: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(profiles, id: \.identity) { p in
                        if p.identity != profiles.first?.identity { rule }
                        profileRow(p).id(p.identity)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(line).allowsHitTesting(false))
                .padding(.horizontal, 26).padding(.vertical, 4)
            }.onAppear { if let active { reader.scrollTo(active, anchor: .center) } }
        }
    }
    private func profileRow(_ p: DictationProfile) -> some View {
        let selected = active == p.identity
        return HStack(spacing: 0) {
            Button { choose(p.identity) } label: {
                HStack(spacing: 12) {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 15)).foregroundStyle(selected ? Color.blue : Color.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(p.name).font(.system(size: 14, weight: .medium)).lineLimit(2)
                            .truncationMode(.middle)
                        Text(p.appTitle + (p.scope == .global ? " · 全局" : " · 应用内"))
                            .font(.system(size: 12)).foregroundStyle(quiet).lineLimit(1)
                    }.frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                    MethodTag(profile: p).frame(width: 110, alignment: .leading)
                    Text(p.key.label).font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 8).frame(minWidth: 42, minHeight: 25)
                        .background(Color(red: 0.97, green: 0.98, blue: 0.99), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(line))
                        .frame(width: 70)
                }.padding(.leading, 15).padding(.vertical, 10)
                    .frame(minHeight: 67).contentShape(Rectangle())
            }.disabled(locked).accessibilityAddTraits(selected ? .isSelected : []).help(p.name)
            Button { edit(p) } label: {
                Image(systemName: "ellipsis").font(.system(size: 15, weight: .medium))
                    .foregroundStyle(quiet).frame(width: 48, height: 48).contentShape(Rectangle())
            }.accessibilityLabel("编辑 " + p.name).help("编辑配置")
        }.buttonStyle(.plain)
            .background(selected ? Color(red: 0.93, green: 0.96, blue: 1) : .white)
            .overlay(hovered == p.identity ? Color.blue.opacity(0.04).allowsHitTesting(false) : nil)
            .onHover { over in
                if over { hovered = p.identity } else if hovered == p.identity { hovered = nil }
            }
    }

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            Text(title).allowsHitTesting(false)
            Spacer(minLength: 4)
            control().frame(width: 198, alignment: .leading)
        }.padding(.horizontal, 15).frame(minHeight: 48).background(blank)
    }

    private func field(_ id: Field, title: String, placeholder: String, text: Binding<String>) -> some View {
        TextField(title, text: text, prompt: Text(placeholder))
            .textFieldStyle(.plain).labelsHidden().focused($focused, equals: id)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 10).frame(height: 32)
            .background(.white, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(focused == id ? Color.accentColor : line, lineWidth: focused == id ? 1.6 : 1)
                .allowsHitTesting(false))
            .contentShape(Rectangle()).onTapGesture { focused = id }
            .onSubmit { endInput() }
            .onExitCommand { endInput() }
    }

    private func choice(_ label: String, title: String, icon: String = "chevron.down") -> some View {
        HStack(spacing: 6) {
            Text(title).lineLimit(1)
            Spacer()
            Image(systemName: icon).font(.system(size: 11)).foregroundStyle(quiet)
        }
        .padding(.horizontal, 10).frame(height: 32)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(line))
        .contentShape(Rectangle()).accessibilityElement(children: .ignore)
        .accessibilityLabel(label + "，" + title)
    }

    private func editor(_ p: Binding<DictationProfile>) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                row("关联应用") {
                    HStack(spacing: 6) {
                        field(.app, title: "关联应用", placeholder: "输入应用名", text: $appName)
                        Button { endInput(); chooseApplication() } label: {
                            Image(systemName: "folder").frame(width: 32, height: 32)
                                .background(.white, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(line))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("选择应用").help("选择 Mac 上的应用")
                    }
                }
                rule
                row("配置名称") {
                    field(.name, title: "配置名称", placeholder: "输入配置名称", text: p.name)
                }
                rule
                row("快捷键范围") {
                    Menu {
                        Picker("快捷键范围", selection: p.scope) {
                            Text("应用内").tag(DictationProfile.Scope.foreground)
                            Text("全局").tag(DictationProfile.Scope.global)
                        }.pickerStyle(.inline)
                    } label: { choice("快捷键范围", title: draft.scope == .global ? "全局" : "应用内") }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                }
                if draft.scope == .foreground {
                    rule
                    row("开始时切回应用") {
                        Toggle("开始时切回应用", isOn: p.activate).labelsHidden().toggleStyle(.switch)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                rule
                row("启停方式") {
                    Menu {
                        Picker("启停方式", selection: Binding(get: { draft.hold == true },set: { draft.hold = $0 })) {
                            Text("点按说话/停止").tag(false)
                            Text("长按说话").tag(true)
                        }.pickerStyle(.inline)
                    } label: { choice("启停方式", title: draft.method) }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                }
                rule
                row("快捷键") {
                    HStack(spacing: 6) {
                        Button {
                            focused = nil
                            captureID = UUID()
                            capturing.toggle()
                            error = ""
                        } label: {
                            choice("快捷键", title: capturing ? "请按快捷键…" : draft.key.valid ? draft.key.label : "录入快捷键", icon: "keyboard")
                        }.buttonStyle(.plain)
                        .background {
                            if capturing { capture(captureID) }
                        }
                        if draft.scope == .global && (capturing || draft.key != .globe) {
                            Button("Fn") { endInput(); draft.key = .globe; error = "" }.help("使用地球键")
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(line).allowsHitTesting(false))
            Text(capturing ? "按下组合键，按 Esc 取消。支持 ⌃ 或 ⌥ 加字母、⇧⌘ 加字母和全局 Fn。" :
                    draft.scope == .foreground && draft.key == .globe ? "Fn 仅支持全局，请重新录入应用内快捷键。" :
                    "请将快捷键和启停方式与目标应用保持一致。")
                .font(.system(size: 12)).foregroundStyle(quiet).fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8).onTapGesture { endInput() }
        }
        .onChange(of: appName) { error = "" }
        .onChange(of: draft.name) { error = "" }
        .onChange(of: draft.scope) { endInput(); error = "" }
        .onChange(of: draft.hold) { endInput() }
        .onChange(of: draft.activate) { endInput() }
    }

    private func capture(_ id: UUID) -> some View {
        KeyCapture { key in
            guard capturing, id == captureID else { return }
            capturing = false
            guard let key else { return }
            guard key.valid else { error = "不支持这个组合，请重新录入。"; return }
            draft.key = key
        }
    }
}
