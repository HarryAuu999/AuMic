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
    private(set) var address = ""
    private let dataDirectory: URL
    private var server: ReceiverCoordinator?
    private let startupRecovery: InputMode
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
        if startupRecovery.pending { restoreSavedInput() }
        do {
            let settings = try JSONDecoder().decode(LocalSettings.self, from: Data(contentsOf: dataDirectory.appendingPathComponent("config.json")))
            guard settings.inputDeviceUID?.isEmpty != true, settings.outputDeviceUID?.isEmpty != true else {
                throw ProtocolFailure(400, "虚拟音频设备标识不能为空")
            }
            address = "http://\(settings.host):\(settings.port)"
            server = try ReceiverCoordinator(host: settings.host, port: settings.port, token: settings.token,
                                    directory: dataDirectory.appendingPathComponent("recordings"),
                                    outputUID: settings.outputDeviceUID ?? InputDevices.sendUID, managed: true,
                                    saveDiagnostics: UserDefaults.standard.bool(forKey: ReceiverData.saveDiagnosticsKey),
                                    settings: .saved(in: .standard),
                                    inputUID: settings.inputDeviceUID ?? InputDevices.inputUID) { [weak self] update in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    var next = update
                    if next.message.isEmpty { next.message = self.snapshot.message }
                    self.snapshot = next
                }
            }
            if let server {
                server.start()
                sleepObservation = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
                    .sink { [weak server] _ in server?.interruptForSleep() }
            }
        } catch {
            if !snapshot.pending { snapshot.route = "接收端未启动" }
            snapshot.message = "启动失败：\(error.localizedDescription)。请检查 AuMic 的安装和配置。"
        }
    }
    func configureDictation(_ settings: ReceiverDictationSettings) { server?.configureDictation(settings) }
    func prepareManualInput() { server?.prepareManualInput() }
    func setSaveDiagnostics(_ enabled: Bool) { server?.setSaveDiagnostics(enabled) }
    func exitMode() {
        guard !restoringInput else { return }
        if let server {
            restoringInput = true
            server.exitMode { [weak self] in
                DispatchQueue.main.async { self?.restoringInput = false }
            }
            return
        }
        // With no server there can be no active capture or playback to drain.
        restoreSavedInput()
    }
    private func restoreSavedInput() {
        var next = snapshot
        do {
            try startupRecovery.restore()
            next.route = "已停用手表麦克风"
        } catch {
            next.route = "恢复输入失败：" + error.localizedDescription
        }
        next.pending = startupRecovery.pending
        next.needsRecovery = next.pending
        snapshot = next
    }
    func reveal() { NSWorkspace.shared.open(dataDirectory.appendingPathComponent("recordings")) }
    func play(_ s: SessionSnapshot) { NSWorkspace.shared.open(URL(fileURLWithPath: s.file)) }
}
@MainActor final class ReceiverQuitDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !ReceiverModel.canQuit(in: ReceiverData.directory) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "先恢复原麦克风"
        alert.informativeText = "请先结束手表录音和 Codex 听写，再点“恢复原麦克风”。"
        alert.runModal()
        sender.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
        return .terminateCancel
    }
}
struct AuMicReceiverApp: App {
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(ReceiverQuitDelegate.self) private var quitDelegate
    @AppStorage(ReceiverDictationSettings.shortcutKey) private var option = "⇧⌘D"
    @AppStorage(ReceiverData.saveDiagnosticsKey) private var saveDiagnostics = false
    @AppStorage(ReceiverDictationSettings.bringForwardKey) private var bringForward = false
    @AppStorage(ReceiverDictationSettings.automaticKey) private var linkDictation = true
    @State private var confirmExit = false
    @StateObject private var model = ReceiverModel()
    @State private var settingsOpen = false
    @State private var detailsOpen = false
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    private var receivingAudio: Bool { model.snapshot.recordings.contains { $0.session.state == "receiving" } }
    private var playingTail: Bool { model.snapshot.recordings.contains { $0.playback?.state == "draining" } }
    private var dictationSettings: ReceiverDictationSettings {
        ReceiverDictationSettings(automatic: linkDictation, shortcut: option, bringForward: bringForward)
    }
    private var automatic: Bool { model.snapshot.automatic }
    private var settingsLocked: Bool { model.snapshot.dictationSettingsLocked }
    private var automaticControl: Binding<Bool> {
        Binding(get: { linkDictation }, set: { enabled in
            linkDictation = enabled
            model.configureDictation(dictationSettings)
        })
    }
    private var inputName: String {
        switch model.snapshot.inputUID {
        case InputDevices.inputUID: "BlackHole 2ch"
        case "BuiltInMicrophoneDevice": "Mac 内置麦克风"
        default: model.snapshot.inputUID
        }
    }
    private var canEnterMode: Bool {
        model.snapshot.online && !model.snapshot.busy && !model.snapshot.pending
    }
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
                ? "请确认 Codex 听写已停止，再恢复原麦克风。"
                : "请重试恢复原麦克风。"
        }
        if !model.snapshot.online { return model.snapshot.message }
        if !model.snapshot.prepared { return "进入后，可用手表麦克风录音。" }
        if receivingAudio { return "说完后，先在手表点「停止采集」。" }
        if playingTail { return automatic ? "尾音播完后会自动结束听写。" : "等尾音播完，再在 Codex 停止听写。" }
        if model.snapshot.linkState == .stopping { return "正在等待 Codex 停止，请稍候。" }
        if automatic {
            return bringForward ? "打开要听写的 Codex 草稿，确认听写关闭，然后在手表点开始。"
                : "将要听写的 Codex 草稿放在前台，确认听写关闭，然后在手表点开始。"
        }
        return "先点 Codex 麦克风，再在手表开始。手表停止后，等尾音播完再到 Codex 点停止。"
    }
    var body: some Scene {
        Window("AuMic", id: "receiver") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("WATCH 麦克风").font(.caption).foregroundStyle(.secondary)
                        Text(title).font(.system(size: 34, weight: .bold))
                        Text(hint).foregroundStyle(.secondary)
                        HStack {
                            if !model.snapshot.prepared && !model.snapshot.pending {
                                Button("进入手表收音模式", action: model.prepareManualInput)
                                .buttonStyle(.borderedProminent)
                                .disabled(!canEnterMode)
                            }
                            if model.snapshot.pending && !model.snapshot.busy {
                                Button("恢复原麦克风", action: restoreOriginalInput)
                                    .disabled(model.restoringInput)
                            }
                        }
                    }
                    Spacer()
                    Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 104, height: 104)
                }.padding(24).background(Color(red: 0.54, green: 0.68, blue: 0.76).opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
                LabeledContent("Mac 当前输入", value: inputName)
                Divider()
                LabeledContent("Codex 听写", value: automatic ? "由手表开始和停止" : "在 Codex 手动开始和停止")
                Divider()
                HStack {
                    Text(model.snapshot.online ? "Mac 接收服务已启动" : "Mac 接收服务未启动").foregroundStyle(.secondary)
                    Spacer()
                    Button(detailsOpen ? "收起详情" : "连接与录音详情") { detailsOpen.toggle() }
                }
                if detailsOpen {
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
                List(model.snapshot.recordings.reversed()) { recording in
                    let session = recording.session
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(session.state == "complete" ? "已完成" : session.state == "failed" ? "失败 · 部分音频" : "持续接收中")
                                .foregroundStyle(session.state == "failed" ? .red : .primary)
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
                    }.padding(.vertical, 4)
                }
                }
            }.padding(24).frame(minWidth: 620, minHeight: detailsOpen ? 700 : 340)
            .onChange(of: saveDiagnostics) { _, enabled in model.setSaveDiagnostics(enabled) }
            .onChange(of: option) { _, _ in model.configureDictation(dictationSettings) }
            .onChange(of: bringForward) { _, _ in model.configureDictation(dictationSettings) }
            .toolbar { Button("设置") { settingsOpen = true } }
            .sheet(isPresented: $settingsOpen) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("设置").font(.title2.bold())
                    Toggle("由手表自动控制 Codex 听写", isOn: automaticControl)
                        .disabled(settingsLocked)
                    Text("一段录音结束后，可直接切换。手表收音模式会保持开启。")
                        .font(.callout).foregroundStyle(.secondary)
                    if linkDictation {
                        Text("在手表收音模式中，手表开始和停止采集时会控制 Codex 听写。")
                            .font(.callout).foregroundStyle(.secondary)
                        Toggle("手表开始时切回 Codex", isOn: $bringForward).disabled(settingsLocked)
                        Picker("Codex 听写快捷键", selection: $option) {
                            ForEach(["⇧⌘D", "⌃⌥D"], id: \.self) { Text($0) }
                        }.disabled(settingsLocked)
                        Button("授权发送听写快捷键…") { DictationShortcut.requestPermission() }
                    }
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
                    Button("完成") { settingsOpen = false }
                }.padding(24)
                    .onAppear { loginStatus = SMAppService.mainApp.status }
            }
            .alert("恢复原麦克风？", isPresented: $confirmExit) {
                Button("恢复原麦克风") { model.exitMode() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("如果 Codex 还在听写，请先停止。确认后，Mac 将切回使用手表前的输入。")
            }
        }
        MenuBarExtra("AuMic", systemImage: "applewatch") {
            VStack(alignment: .leading, spacing: 12) {
                if model.restoringInput {
                    ProgressView("正在恢复原麦克风…")
                        .controlSize(.small)
                } else if model.snapshot.needsRecovery {
                    Label(model.snapshot.recoveryTitle, systemImage: "exclamationmark.triangle")
                } else {
                    Toggle("手表收音模式", isOn: Binding(
                        get: { model.snapshot.prepared },
                        set: { enabled in
                            if enabled { model.prepareManualInput() }
                            else { restoreOriginalInput() }
                        }
                    ))
                    .toggleStyle(.switch)
                    .disabled(model.snapshot.prepared ? model.snapshot.busy : !canEnterMode)
                }

                Toggle("手表控制 Codex 听写", isOn: automaticControl)
                    .toggleStyle(.switch)
                    .disabled(settingsLocked || model.restoringInput)

                LabeledContent("Mac 当前输入", value: inputName)
                    .font(.callout)
                    .foregroundStyle(.secondary)

                if model.snapshot.busy || !model.snapshot.online || !model.snapshot.feedback.isEmpty || model.snapshot.needsRecovery {
                    Text(hint)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.snapshot.needsRecovery && !model.snapshot.busy && !model.restoringInput {
                    Button("恢复原麦克风…", action: restoreOriginalInput)
                }

                Divider()
                HStack {
                    Button("打开 AuMic", action: showReceiverWindow)
                    Spacer()
                    Button("退出 AuMic") { NSApplication.shared.terminate(nil) }
                }
                .controlSize(.small)
            }
            .padding(16)
            .frame(width: 280)
        }
        .menuBarExtraStyle(.window)
    }

    private func showReceiverWindow() {
        openWindow(id: "receiver")
        NSApplication.shared.activate()
    }

    private func restoreOriginalInput() {
        if model.snapshot.linkState == .uncertain || !automatic {
            showReceiverWindow()
            confirmExit = true
        } else {
            model.exitMode()
        }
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
