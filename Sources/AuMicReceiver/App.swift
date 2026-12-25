import SwiftUI
import AppKit
import AuMicCore
import Combine
import ServiceManagement

struct LocalSettings: Codable {
    let host: String
    let port: UInt16
    let token: String
    let inputDeviceUID: String?
    let outputDeviceUID: String?
}
enum ReceiverData {
    static let saveDiagnosticsKey = "SaveRecordingDiagnostics"
    static var directory: URL {
        if let root = ProcessInfo.processInfo.environment["AUMIC_ROOT"] ?? Bundle.main.object(forInfoDictionaryKey: "AuMicRoot") as? String {
            return URL(fileURLWithPath: root).appendingPathComponent(".local")
        }
        if Bundle.main.bundleIdentifier == "com.harry.aumic.mac" {
            return URL.applicationSupportDirectory.appendingPathComponent("AuMic", isDirectory: true)
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".local")
    }
}
@MainActor final class ReceiverModel: ObservableObject {
    @Published private(set) var snapshot = ReceiverSnapshot()
    @Published private(set) var restoringInput = false
    @Published private(set) var switchingMicrophone = false
    private(set) var microphones: [MicrophoneRoute] = [.gold, .blackHole]
    private(set) var address = ""
    private let dataDirectory: URL
    private var server: ReceiverCoordinator?
    private let startupRecovery: InputMode
    @Published private(set) var checkingApp = false
    private let appCheck = DictationAppCheck()
    private var terminationObservation: AnyCancellable?
    private var sleepObservation: AnyCancellable?
    nonisolated static func recoveryJournal(in directory: URL) -> URL {
        directory.appendingPathComponent("input-recovery.json")
    }
    static func canQuit(in directory: URL) -> Bool {
        !FileManager.default.fileExists(atPath: recoveryJournal(in: directory).path)
    }
    init(dataDirectory: URL = ReceiverData.directory,
         current: @escaping () throws -> String = InputDevices.current,
         select: @escaping (String) throws -> Void = InputDevices.select) {
        self.dataDirectory = dataDirectory
        startupRecovery = InputMode(journal: Self.recoveryJournal(in: dataDirectory), target: InputDevices.inputUID,
                                    current: current, select: select)
        restoreSavedInput()
        do {
            let settings = try JSONDecoder().decode(LocalSettings.self, from: Data(contentsOf: dataDirectory.appendingPathComponent("config.json")))
            guard settings.inputDeviceUID?.isEmpty != true, settings.outputDeviceUID?.isEmpty != true else {
                throw ProtocolFailure(400, "虚拟音频设备标识不能为空")
            }
            address = "http://\(settings.host):\(settings.port)"
            let configured = MicrophoneRoute(input: settings.inputDeviceUID ?? InputDevices.inputUID,
                                             output: settings.outputDeviceUID ?? InputDevices.sendUID)
            microphones = MicrophoneRoute.choices(configured: configured)
            let saved = UserDefaults.standard.string(forKey: MicrophoneRoute.preference)
            let selected: MicrophoneRoute
            if saved == nil, settings.inputDeviceUID == nil, settings.outputDeviceUID == nil,
               (try? MicrophoneRoute.gold.validate()) != nil {
                selected = .gold
            } else {
                selected = MicrophoneRoute.initial(configured: configured, saved: saved)
            }
            snapshot.microphone = selected
            if Bundle.main.bundleIdentifier == "com.harry.aumic.mac" {
                let defaults = UserDefaults.standard
                if defaults.data(forKey: DictationProfile.storage) == nil,
                   defaults.object(forKey: ReceiverDictationSettings.targetKey) == nil,
                   defaults.object(forKey: ReceiverDictationSettings.automaticKey) == nil {
                    defaults.set(try JSONEncoder().encode(DictationProfile.presets()), forKey: DictationProfile.storage)
                }
            }
            server = try ReceiverCoordinator(host: settings.host, port: settings.port, token: settings.token,
                                    directory: dataDirectory.appendingPathComponent("recordings"),
                                    outputUID: selected.output, managed: true,
                                    saveDiagnostics: UserDefaults.standard.bool(forKey: ReceiverData.saveDiagnosticsKey),
                                    settings: .saved(in: .standard),
                                    inputUID: selected.input,
                                    watchAppReady: { [weak self] choice in
                if DictationAppCheck.isRunning(choice.target.bundle) { return true }
                DispatchQueue.main.async { [weak self] in
                    guard let self, snapshot.prepared, !snapshot.dictationSettingsLocked else { return }
                    checkApp(choice.target, intent: .change) { [weak self] in
                        guard let self else { return }
                        UserDefaults.standard.set(choice.target.rawValue, forKey: ReceiverDictationSettings.targetKey)
                        UserDefaults.standard.set(true, forKey: ReceiverDictationSettings.automaticKey)
                        configureDictation(choice)
                    }
                }
                return false
            }) { [weak self] update in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    var next = update
                    if next.message.isEmpty { next.message = self.snapshot.message }
                    self.snapshot = next
                }
            }
            if let server {
                server.start()
                terminationObservation = NSWorkspace.shared.notificationCenter
                    .publisher(for: NSWorkspace.didTerminateApplicationNotification)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] event in
                        guard let self, let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                              snapshot.prepared, snapshot.automatic, app.bundleIdentifier == snapshot.target.bundle else { return }
                        checkApp(snapshot.target, intent: .reopen) {}
                    }
                sleepObservation = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
                    .sink { [weak server] _ in server?.interruptForSleep() }
            }
        } catch {
            if !snapshot.pending { snapshot.route = "接收端未启动" }
            snapshot.message = "启动失败：\(error.localizedDescription)。请检查 AuMic 的安装和配置。"
        }
    }
    func switchMicrophone(to route: MicrophoneRoute) {
        guard let server, !switchingMicrophone, !restoringInput, !snapshot.dictationSettingsLocked,
              route != snapshot.microphone else { return }
        switchingMicrophone = true
        server.switchMicrophone(to: route) { [weak self] success in
            DispatchQueue.main.async { [weak self] in
                if success { UserDefaults.standard.set(route.name, forKey: MicrophoneRoute.preference) }
                self?.switchingMicrophone = false
            }
        }
    }
    func configureDictation(_ settings: ReceiverDictationSettings) { server?.configureDictation(settings) }
    func checkApp(_ target: DictationTarget?, intent: DictationAppCheck.Intent,
                  then apply: @escaping @MainActor () -> Void) {
        guard !checkingApp else { return }
        guard let target, !appCheck.running(target.bundle) else { apply(); return }
        let previous = snapshot
        checkingApp = true
        Task { @MainActor in
            defer { checkingApp = false }
            do {
                guard try await appCheck.allow(target, for: intent),
                      snapshot.prepared == previous.prepared, snapshot.target == previous.target,
                      snapshot.automatic == previous.automatic, !restoringInput, !switchingMicrophone,
                      !snapshot.dictationSettingsLocked else { return }
                apply()
            } catch {
                let alert = NSAlert()
                alert.messageText = "未能启动 \(target.name)"
                alert.informativeText = "请在 Mac 上打开应用，或在「管理听写应用」中重新选择应用。"
                alert.runModal()
            }
        }
    }
    func prepareManualInput() {
        checkApp(snapshot.automatic ? snapshot.target : nil, intent: .enable) { [weak self] in
            self?.server?.prepareManualInput()
        }
    }
    func setSaveDiagnostics(_ enabled: Bool) { server?.setSaveDiagnostics(enabled) }
    static func acceptInputRisk() -> Bool {
        let alert = NSAlert()
        alert.messageText = "听写可能还在收音"
        alert.informativeText = "切回原麦克风后，听写应用可能录到周围的声音。建议先取消，手动停止听写后再关闭手表收音。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "仍然切换麦克风")
        return alert.runModal() == .alertSecondButtonReturn
    }
    func exitMode(consent: String? = nil) {
        guard !restoringInput else { return }
        if let server {
            restoringInput = true
            server.exitMode(consent: consent) { [weak self] risk in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.restoringInput = false
                    if let risk, Self.acceptInputRisk() { self.exitMode(consent: risk) }
                }
            }
            return
        }
        // With no server there can be no active capture or playback to drain.
        restoreSavedInput()
    }
    private func restoreSavedInput() {
        var next = snapshot
        do {
            try startupRecovery.restoreAfterWatchMode()
            next.route = "已停用手表麦克风"
        } catch {
            next.route = "恢复输入失败：" + error.localizedDescription
        }
        next.pending = startupRecovery.pending
        next.needsRecovery = next.pending
        snapshot = next
    }
    func requestQuit(ending id: String?, consent: String? = nil) async -> ReceiverCoordinator.QuitResult {
        guard let server else {
            if startupRecovery.pending { restoreSavedInput() }
            return startupRecovery.pending ? .failed(snapshot.route) : .ready
        }
        return await withCheckedContinuation { continuation in
            server.requestQuit(ending: id, consent: consent) { continuation.resume(returning: $0) }
        }
    }
    func reveal() { NSWorkspace.shared.open(dataDirectory.appendingPathComponent("recordings")) }
    func play(_ s: SessionSnapshot) { NSWorkspace.shared.open(URL(fileURLWithPath: s.file)) }
}
@MainActor final class ReceiverQuitDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    static let model = ReceiverModel()
    func applicationWillTerminate(_ notification: Notification) { DictationShortcut.held.finish() }
    private var pending = false
    private var readyToQuit = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Keep the normal main run loop alive for dictation and the final audio callbacks.
        if readyToQuit { return .terminateNow }
        guard !pending else { return .terminateCancel }
        pending = true
        Task { @MainActor in
            let quit = await resolveQuit()
            pending = false
            if quit {
                readyToQuit = true
                sender.terminate(nil)
            }
        }
        return .terminateCancel
    }

    private func resolveQuit() async -> Bool {
        var confirmedID: String?
        var consent: String?
        while true {
            switch await Self.model.requestQuit(ending: confirmedID, consent: consent) {
            case .risk(let id):
                guard ReceiverModel.acceptInputRisk() else { return false }
                consent = id
            case .ready: return true
            case .recording(let id):
                let alert = NSAlert()
                alert.messageText = "正在收音，要结束并退出 AuMic 吗？"
                alert.informativeText = "Mac 会播完已收到的声音。手表还没传到 Mac 的部分会丢失。"
                alert.addButton(withTitle: "继续收音")
                alert.addButton(withTitle: "结束收音并退出")
                guard alert.runModal() == .alertSecondButtonReturn else { return false }
                confirmedID = id
            case .failed(let reason):
                let alert = NSAlert()
                alert.messageText = "AuMic 暂时无法退出"
                alert.informativeText = reason
                alert.addButton(withTitle: "重试")
                alert.addButton(withTitle: "取消退出")
                guard alert.runModal() == .alertFirstButtonReturn else { return false }
                confirmedID = nil
                consent = nil
            }
        }
    }
}
struct AuMicReceiverApp: App {
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(ReceiverQuitDelegate.self) private var quitDelegate
    @AppStorage(ReceiverDictationSettings.targetKey) private var selectedID = "Codex"
    @AppStorage(DictationProfile.storage) private var profileData = Data()
    @State private var editingProfile = false
    private var profiles: [DictationProfile] { DictationProfile.list(profileData) }
    private var target: DictationTarget? { DictationTarget.resolve(selectedID, profiles: profiles) }
    @AppStorage(ReceiverDictationSettings.shortcutKey) private var option = "⇧⌘D"
    @AppStorage(ReceiverData.saveDiagnosticsKey) private var saveDiagnostics = false
    @AppStorage(ReceiverDictationSettings.bringForwardKey) private var bringForward = false
    @AppStorage(ReceiverDictationSettings.automaticKey) private var linkDictation = true
    @StateObject private var model = ReceiverQuitDelegate.model
    @State private var settingsOpen = false
    @State private var detailsOpen = false
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    private var receivingAudio: Bool { model.snapshot.recordings.contains { $0.session.state == "receiving" } }
    private var playingTail: Bool { model.snapshot.recordings.contains { $0.playback?.state == "draining" } }
    private var dictationSettings: ReceiverDictationSettings {
        ReceiverDictationSettings(automatic: linkDictation && target != nil, shortcut: option, bringForward: bringForward, target: target ?? .codex)
    }
    private var automatic: Bool { model.snapshot.automatic }
    private var settingsLocked: Bool { model.checkingApp || model.snapshot.dictationSettingsLocked || model.restoringInput || model.switchingMicrophone }
    private var microphonePicker: some View {
        HStack {
            Text("虚拟麦克风")
            Spacer()
            if model.switchingMicrophone { ProgressView().controlSize(.small) }
            Picker("虚拟麦克风", selection: Binding(
                get: { model.snapshot.microphone }, set: { model.switchMicrophone(to: $0) }
            )) {
                ForEach(model.microphones, id: \.self) { route in
                    Text(route.name).tag(route)
                }
            }
            .labelsHidden().frame(width: 135)
            .disabled(settingsLocked || !model.snapshot.online)
        }
    }
    private var entries: [DictationProfile] {
        DictationProfile.choices(profiles, option: option, focus: bringForward, legacy: true)
    }
    private var selected: String? { linkDictation ? target?.rawValue : nil }
    private func choose(_ value: String?) {
        let candidate = value.flatMap { DictationTarget.resolve($0, profiles: profiles) }
        guard value == nil || candidate != nil else { return }
        model.checkApp(model.snapshot.prepared ? candidate : nil, intent: .change) {
            if let value { selectedID = value }
            linkDictation = value != nil
            model.configureDictation(dictationSettings)
        }
    }
    private func save(_ p: DictationProfile, _ adding: Bool, _ saved: @escaping () -> Void) {
        var values = profiles
        if let i = values.firstIndex(where: { $0.identity == p.identity }) { values[i] = p }
        else { values.append(p) }
        guard let encoded = try? JSONEncoder().encode(values) else { return }
        let activating = adding || selected == p.identity
        model.checkApp(model.snapshot.prepared && activating ? .custom(p) : nil, intent: .change) {
            profileData = encoded
            if adding { selectedID = p.identity; linkDictation = true }
            model.configureDictation(dictationSettings)
            saved()
        }
    }
    private var targetPicker: some View {
        HStack {
            Text("听写应用").fixedSize()
            Spacer()
            ProfilePicker(profiles: entries, active: selected, choose: choose).disabled(settingsLocked)
        }
    }
    private var menuStatus: String {
        if model.restoringInput { return "恢复中" }
        if model.snapshot.needsRecovery { return "待恢复" }
        if !model.snapshot.online { return "未就绪" }
        if receivingAudio { return "录音中" }
        if playingTail || model.snapshot.busy { return "处理中" }
        return usingWatch ? "已开启" : "已关闭"
    }
    private var modeToggle: some View {
        Toggle("手表收音模式", isOn: Binding(
            get: { model.snapshot.watchSwitchOn },
            set: { enabled in
                if enabled { model.prepareManualInput() } else { model.exitMode() }
            }))
            .labelsHidden().toggleStyle(.switch)
            .disabled(model.checkingApp || model.switchingMicrophone || model.restoringInput || !model.snapshot.canToggleWatch)
    }
    private var usingWatch: Bool { model.snapshot.prepared && model.snapshot.inputUID == model.snapshot.microphone.input }
    private var deviceTitle: String {
        if model.restoringInput || model.snapshot.needsRecovery { return title }
        if usingWatch { return "Apple Watch 麦克风" }
        if model.microphones.contains(where: { $0.input == model.snapshot.inputUID }) { return "虚拟输入 · 未启用手表" }
        return inputName
    }
    private var deviceHint: String {
        if model.snapshot.busy || !model.snapshot.feedback.isEmpty || model.snapshot.needsRecovery || !model.snapshot.online { return hint }
        if !usingWatch { return "打开手表收音模式，使用 Apple Watch 麦克风。" }
        if !automatic { return "在手表上轻点麦克风录音，手动控制听写。" }
        if case .custom(let p) = target {
            return p.scope == .global ? "保持光标在输入位置。手表控制 \(p.name) 全局听写。" : "在 \(p.name) 的输入位置准备好后，轻点手表麦克风。"
        }
        return target == .codex ? "在手表上轻点麦克风开始听写。" : "光标放在输入位置，在手表上轻点麦克风。"
    }
    private var watchSymbol: some View {
        ZStack {
            Image(systemName: "applewatch")
            if usingWatch { Image(systemName: "mic.fill").imageScale(.small).scaleEffect(0.52) }
        }
    }
    private var menuBarWatchIcon: WatchStatusIcon {
        usingWatch ? .enabled : .off
    }
    private var inputName: String { model.snapshot.inputName }
    private var title: String {
        if model.restoringInput { return "正在恢复原麦克风" }
        if model.snapshot.needsRecovery, !model.snapshot.busy { return model.snapshot.recoveryTitle }
        guard model.snapshot.online else { return "接收端未就绪" }
        guard model.snapshot.prepared else { return "手表收音模式已关闭" }
        if receivingAudio { return "正在接收手表声音" }
        if playingTail { return "正在播完尾音" }
        if model.snapshot.linkState == .stopping { return "正在结束听写" }
        return automatic ? "等待手表开始" : "手表收音模式已开启"
    }
    private var hint: String {
        if !model.snapshot.feedback.isEmpty { return model.snapshot.feedback }
        if model.snapshot.needsRecovery, !model.snapshot.busy {
            return model.snapshot.linkState == .uncertain
                ? "请停止听写后关闭手表收音。"
                : "请再次关闭手表收音以切换麦克风。"
        }
        if !model.snapshot.online { return model.snapshot.message }
        if !model.snapshot.prepared { return "进入后，可用手表麦克风录音。" }
        if receivingAudio { return "说完后，先在手表点「停止采集」。" }
        if playingTail { return automatic ? "尾音播完后会自动结束听写。" : "等尾音播完，再手动停止听写。" }
        if model.snapshot.linkState == .stopping { return "正在等待听写停止，请稍候。" }
        if automatic {
            if case .custom(let p) = target { return "请确认 \(p.name) 已打开，听写快捷键为 \(p.key.label)。" }
            if target == .chatterfly { return "将光标放在要输入的位置，保持 Chatterfly 听写关闭，在手表点开始。" }
            return bringForward ? "打开要听写的 Codex 草稿，确认听写关闭，然后在手表点开始。"
                : "将要听写的 Codex 草稿放在前台，确认听写关闭，然后在手表点开始。"
        }
        return "请自行开始听写。手表停止后，等尾音播完再结束听写。"
    }
    private var home: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 15) {
                Group { if usingWatch { watchSymbol } else { Image(systemName: "desktopcomputer") } }
                    .font(.system(size: 29)).foregroundStyle(usingWatch ? Color.blue : .secondary)
                    .frame(width: 52,height: 52).background(Color.blue.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
                VStack(alignment: .leading, spacing: 4) {
                    Text("手表收音模式").font(.system(size: 19,weight: .semibold))
                    Text(usingWatch ? "Apple Watch · " + title : "当前输入 · " + inputName)
                        .foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).help(inputName)
                }
                Spacer()
                modeToggle.controlSize(.large)
            }.padding(.horizontal, 26).padding(.vertical, 20)
            ScrollViewReader { reader in
                ScrollView {
                    homeSettings.padding(.horizontal, 26).padding(.top, 3).padding(.bottom, 20)
                }
                .onChange(of: detailsOpen) { _, expanded in
                    if expanded { reader.scrollTo("audioSettings", anchor: .bottom) }
                }
            }
        }
    }
    private var homeSettings: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !model.snapshot.feedback.isEmpty || model.snapshot.needsRecovery || !model.snapshot.online {
                Text(hint).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                targetPicker.padding(.horizontal, 15).frame(height: 52)
                Divider()
                Button { editingProfile = true } label: {
                    HStack { Text("管理听写应用"); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                        .padding(.horizontal,15).frame(height: 52).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
            Button { detailsOpen.toggle() } label: {
                HStack { Text("音频设置"); Spacer(); Image(systemName: detailsOpen ? "chevron.up" : "chevron.down") }
                    .padding(.horizontal,15).frame(height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(.secondary)
            if detailsOpen {
                VStack(spacing: 12) {
                    microphonePicker
                    Divider()
                    HStack {
                        Text("当前输入").fixedSize()
                        Spacer()
                        Text(usingWatch ? "Apple Watch → " + model.snapshot.microphone.name : inputName)
                            .multilineTextAlignment(.trailing).foregroundStyle(.secondary)
                    }
                }.padding(15).background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(red: 0.86, green: 0.89, blue: 0.93)))
                    .id("audioSettings")
            }
        }
    }
    @State private var showLogs = false
    var body: some Scene {
        Window("AuMic", id: "receiver") {
            Group {
                if editingProfile {
                    DictationProfileEditor(profiles: entries, active: selected, choose: choose,
                                           save: save, locked: settingsLocked) { editingProfile = false }
                } else {
                    home
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: 720, maxHeight: .infinity, alignment: .top)
            .frame(minWidth: 490, maxWidth: .infinity, minHeight: 270, maxHeight: .infinity, alignment: .top)
            .background(Color.white)
            .containerBackground(Color.white, for: .window)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .environment(\.colorScheme, .light)
            .onChange(of: saveDiagnostics) { _, enabled in model.setSaveDiagnostics(enabled) }
            .toolbar { Button { settingsOpen = true } label: { Label("设置", systemImage: "slider.horizontal.3") } }
            .sheet(isPresented: $settingsOpen) {
                VStack(spacing: 0) {
                    HStack {
                        Text("设置").font(.system(size: 19, weight: .semibold))
                        Spacer()
                        Button("完成") { settingsOpen = false }.keyboardShortcut(.defaultAction)
                    }.padding(.horizontal, 24).padding(.vertical, 14)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            Button("授权发送听写快捷键…") { DictationShortcut.requestPermission() }
                            Toggle("保存录音和诊断日志", isOn: $saveDiagnostics)
                                .help("开启后开始的录音会保存在此 Mac 上。")
                            Toggle("登录时启动 AuMic", isOn: Binding(
                                get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                                set: setLaunchAtLogin
                            ))
                            if loginStatus == .requiresApproval {
                                Button("在系统设置中允许登录启动") { SMAppService.openSystemSettingsLoginItems() }
                            }
                            if let loginError { Text(loginError).foregroundStyle(.red) }
                            DisclosureGroup("连接与录音详情", isExpanded: $showLogs) {
                                Text("系统输入 · " + inputName)
                                Text(model.snapshot.route).foregroundStyle(.secondary)
                                Text(model.address).textSelection(.enabled)
                                Text(model.snapshot.message).foregroundStyle(.secondary)
                                Text("可信局域网 HTTP 测试版 · 音频未加密，请只说测试句。")
                                    .font(.callout)
                                HStack {
                                    Text("接收记录")
                                    Spacer()
                                    Button("打开录音文件夹", action: model.reveal)
                                }
                                if model.snapshot.recordings.isEmpty {
                                    Text("暂无接收记录").foregroundStyle(.secondary)
                                }
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(model.snapshot.recordings.reversed()) { recording in
                                        let session = recording.session
                                        VStack(alignment: .leading, spacing: 5) {
                                            HStack {
                                                Text(recording.statusLabel)
                                                    .foregroundStyle(recording.failed ? .red : .primary)
                                                Text(String(format: "%.2f秒 · %d片 · %d帧", Double(session.frames) / 16000, session.chunks, session.frames))
                                                Spacer()
                                                if session.state != "receiving", !session.file.isEmpty {
                                                    Button("回放") { model.play(session) }
                                                }
                                            }
                                            if let output = recording.playback {
                                                Text(output.state == "drained" ? "尾音已播完" : output.state == "failed" ? "实时输出失败：\(output.error ?? "未知错误")" : output.state == "draining" ? "上传已完成 · 正在播放尾音" : output.state == "buffering" ? "输出准备中" : "正在送往系统输入")
                                                    .foregroundStyle(output.state == "failed" ? .red : .secondary)
                                                Text(String(format: "已播 %.2f秒 · 播放排队峰值 %.2f秒 · 欠载 %d次", Double(output.playedFrames) / 16000, Double(output.queueHighWaterFrames) / 16000, output.underrunEpisodes)).font(.caption)
                                            }
                                            Text(session.sessionID.prefix(8)).font(.caption.monospaced())
                                            Text(String(format: "建会话至首块 %.0fms · 最大接收间隔 %.0fms", session.firstChunkWaitMS ?? 0, session.maxGapMS)).font(.caption)
                                            if let peak = recording.bluetooth?.watchPeakQueueFrames {
                                                Text(String(format: "蓝牙发送积压峰值 %.0fms", Double(peak) * 1000 / Double(CaptureLimits.sampleRate))).font(.caption)
                                            } else if session.transport == .wifi {
                                                Text(String(format: "Wi-Fi 上传积压峰值 %.0fms", Double(session.queueHighWaterFrames) * 1000 / Double(CaptureLimits.sampleRate))).font(.caption)
                                            }
                                            if let error = session.error { Text(error).foregroundStyle(.red) }
                                        }.padding(.vertical, 10)
                                        Divider()
                                    }
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
                    }.scrollBounceBehavior(.basedOnSize)
                }
                .frame(width: 494, height: showLogs ? 460 : 265)
                .background(Color.white.ignoresSafeArea())
                .environment(\.colorScheme, .light)
                .onAppear { loginStatus = SMAppService.mainApp.status }
            }
        }
        .defaultSize(width: 625, height: 450)
        .windowResizability(.contentMinSize)
        MenuBarExtra {
            WatchMenuPanel(status: menuStatus, input: usingWatch ? "Apple Watch" : inputName,
                           enabled: usingWatch, showApp: showReceiverWindow) {
                modeToggle
            } picker: {
                ProfilePicker(profiles: entries, active: selected, choose: choose, compact: true)
                    .disabled(settingsLocked)
            } notice: {
                if !model.snapshot.online || !model.snapshot.feedback.isEmpty || model.snapshot.needsRecovery {
                    Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        } label: {
            Image(nsImage: menuBarWatchIcon.image)
                .accessibilityLabel(menuBarWatchIcon.accessibilityLabel)
        }
        .menuBarExtraStyle(.window)
    }

    private func showReceiverWindow() {
        openWindow(id: "receiver")
        NSApplication.shared.activate()
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() }
            else { try service.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        loginStatus = service.status
    }
}

@main enum Launcher {
    static func main() throws {
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1] == "--recover-input-on-exit", let generation = UUID(uuidString: arguments[2]) {
            try InputRecoveryWatcher.runOnParentExit(generation: generation)
        } else if arguments.contains("--headless") {
            let directory = ReceiverData.directory
            let settings = try JSONDecoder().decode(LocalSettings.self, from: Data(contentsOf: directory.appendingPathComponent("config.json")))
            let outputUID = try? String(contentsOf: directory.appendingPathComponent("output-device.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            let server = try ReceiverCoordinator(host: settings.host, port: settings.port, token: settings.token,
                                        directory: directory.appendingPathComponent("recordings"), outputUID: outputUID,
                                        saveDiagnostics: CommandLine.arguments.contains("--save-diagnostics")) { snapshot in
                if !snapshot.message.isEmpty { print(snapshot.message) }
            }
            server.start()
            withExtendedLifetime(server) { dispatchMain() }
        } else { AuMicReceiverApp.main() }
    }
}
