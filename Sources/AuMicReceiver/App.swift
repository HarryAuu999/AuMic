import SwiftUI
import AppKit
import AuMicCore

struct LocalSettings: Codable { let host: String; let port: UInt16; let token: String }
@MainActor final class ReceiverModel: ObservableObject {
    @Published var message = "准备接收程序…"
    @Published var sessions: [SessionSnapshot] = []
    @Published var address = ""
    @Published var playback: [PlaybackSnapshot] = []
    @Published var outputUID: String?
    @Published var route = "正在检查输入…"
    @Published var prepared = false
    @Published var pending = false
    @Published var online = false
    @Published var inputUID = "未知"
    @Published var linkState = "disabled"
    @Published var feedback = ""
    let root: URL
    private var server: HTTPServer?
    private let startupRecovery: InputMode
    static var configuredRoot: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["AUMIC_ROOT"] ?? (Bundle.main.object(forInfoDictionaryKey: "AuMicRoot") as? String) ?? FileManager.default.currentDirectoryPath)
    }
    static func recoveryJournal(in root: URL) -> URL {
        root.appendingPathComponent(".local/input-recovery.json")
    }
    static func canQuit(in root: URL) -> Bool {
        !FileManager.default.fileExists(atPath: recoveryJournal(in: root).path)
    }
    init(root: URL = ReceiverModel.configuredRoot,
         current: @escaping () throws -> String = InputDevices.current,
         select: @escaping (String) throws -> Void = InputDevices.select) {
        self.root = root
        startupRecovery = InputMode(journal: Self.recoveryJournal(in: root), target: InputDevices.inputUID,
                                    current: current, select: select)
        pending = startupRecovery.pending
        if pending { route = "先在 Codex 停止听写，再恢复原麦克风。" }
        do {
            let settings = try JSONDecoder().decode(LocalSettings.self, from: Data(contentsOf: root.appendingPathComponent(".local/config.json")))
            address = "http://\(settings.host):\(settings.port)"
            outputUID = InputDevices.sendUID
            server = try HTTPServer(host: settings.host, port: settings.port, token: settings.token, directory: root.appendingPathComponent(".local/recordings"), outputUID: outputUID, managed: true, modeUpdate: { [weak self] text, prepared, pending, online, uid, linkState, feedback in
                Task { @MainActor in self?.route = text; self?.prepared = prepared; self?.pending = pending
                    self?.online = online; self?.inputUID = uid; self?.linkState = linkState; self?.feedback = feedback
                }
            }) { [weak self] message, sessions, playback in
                Task { @MainActor [weak self] in
                    if !message.isEmpty { self?.message = message }; self?.sessions = sessions; self?.playback = playback
                }
            }
            server?.start()
        } catch { if !pending { route = "接收端未启动" }; message = "启动失败：\(error.localizedDescription)。请运行“启动 AuMic.command”。" }
    }
    func prepare(_ option: String, linkDictation: Bool, bringForward: Bool) { server?.prepare(option: option, linkDictation: linkDictation, bringForward: bringForward) }
    func exitMode() {
        if let server { server.exitMode(); return }
        // With no server there can be no active capture or playback to drain.
        do {
            try startupRecovery.restore()
            route = "已停用手表麦克风"
        } catch {
            route = "恢复输入失败：" + error.localizedDescription
        }
        pending = startupRecovery.pending
    }
    func reveal() { NSWorkspace.shared.open(root.appendingPathComponent(".local/recordings")) }
    func play(_ s: SessionSnapshot) { NSWorkspace.shared.open(URL(fileURLWithPath: s.file)) }
}
@MainActor final class ReceiverQuitDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !ReceiverModel.canQuit(in: ReceiverModel.configuredRoot) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "先恢复原麦克风"
        alert.informativeText = "请先结束手表录音和 Codex 听写，再点“恢复原麦克风”。"
        alert.runModal()
        sender.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
        return .terminateCancel
    }
}
struct AuMicReceiverApp: App {
    @NSApplicationDelegateAdaptor(ReceiverQuitDelegate.self) private var quitDelegate
    @AppStorage("P1Shortcut") private var option = "⇧⌘D"
    @State private var bringForward = false
    @State private var linkDictation = true
    @State private var confirmExit = false
    @StateObject private var model = ReceiverModel()
    @StateObject private var bleReceiver = BLEAudioReceiver()
    @State private var settingsOpen = false
    @State private var detailsOpen = false
    private var receivingAudio: Bool { model.sessions.contains { $0.state == "receiving" } }
    private var playingTail: Bool { model.playback.contains { $0.state == "draining" } }
    private var canRearm: Bool {
        model.prepared && linkDictation && (model.linkState == "ended" || model.linkState == "uncertain")
    }
    private var title: String {
        if model.pending && !model.prepared { return "需要恢复原麦克风" }
        guard model.online else { return "接收端未就绪" }
        guard model.prepared else { return "手表麦克风未启用" }
        if receivingAudio { return "正在接收手表声音" }
        if playingTail { return "正在播完尾音" }
        if model.linkState == "uncertain" { return "请确认 Codex 听写状态" }
        if model.linkState == "ended" { return "音频已全部送出" }
        return "手表麦克风已启用"
    }
    private var hint: String {
        if !model.feedback.isEmpty { return model.feedback }
        if model.pending && !model.prepared { return model.route }
        if !model.online { return model.message }
        if !model.prepared { return "启用后，Mac 会用手表的声音作为麦克风输入。" }
        if receivingAudio { return "说完后，先在手表点「停止采集」。" }
        if playingTail { return "等最后一段声音送完，再结束 Codex 听写。" }
        if canRearm { return "如需再用手表控制听写，请先确认 Codex 听写已停止。" }
        if linkDictation {
            return bringForward ? "打开要听写的 Codex 对话，在手表点开始。看到 Codex 听写波形后再讲话。"
                : "点回 Codex 草稿框，在手表点开始。看到 Codex 听写波形后再讲话。"
        }
        return "先点 Codex 麦克风，再在手表开始。手表停止后，等尾音播完再到 Codex 点停止。"
    }
    var body: some Scene {
        WindowGroup("AuMic") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("WATCH 麦克风").font(.caption).foregroundStyle(.secondary)
                        Text(title).font(.system(size: 34, weight: .bold))
                        Text(hint).foregroundStyle(.secondary)
                        HStack {
                            if !model.pending || canRearm {
                                Button(canRearm ? "已停止，重新启用自动听写" : "使用手表麦克风") {
                                    model.prepare(option, linkDictation: linkDictation, bringForward: bringForward)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(!model.online || receivingAudio || playingTail)
                            }
                            if model.pending {
                                Button("恢复原麦克风") { confirmExit = true }
                                    .disabled(receivingAudio || playingTail)
                            }
                        }
                    }
                    Spacer()
                    Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 104, height: 104)
                }.padding(24).background(Color(red: 0.54, green: 0.68, blue: 0.76).opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
                LabeledContent("Mac 当前输入", value: model.inputUID == InputDevices.inputUID ? "BlackHole 2ch" : model.inputUID == "BuiltInMicrophoneDevice" ? "Mac 内置麦克风" : model.inputUID)
                Divider()
                LabeledContent("Codex 听写", value: linkDictation ? "由手表开始和停止" : "在 Codex 手动开始和停止")
                Divider()
                HStack {
                    Text(model.online ? "Mac 接收端在线" : "Mac 接收端离线").foregroundStyle(.secondary)
                    Spacer()
                    Button(detailsOpen ? "收起详情" : "连接与录音详情") { detailsOpen.toggle() }
                }
                if detailsOpen {
                BLEExperimentView(root: ReceiverModel.configuredRoot, receiver: bleReceiver)
                Text(model.address).textSelection(.enabled)
                Text(model.message).foregroundStyle(.secondary)
                Text("可信局域网 HTTP 测试版 · 音频未加密，请只说测试句。\nWatch 点“测试连接”后，此处应显示健康检查；这不代表真机录音已验收。")
                    .font(.callout)
                HStack { Text("收到 \(model.sessions.reduce(0) { $0 + $1.chunks }) 片音频"); Spacer(); Button("打开录音文件夹", action: model.reveal) }
                List(model.sessions.reversed(), id: \.sessionID) { session in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(session.state == "complete" ? "已完成" : session.state == "failed" ? "失败 · 部分音频" : "持续接收中")
                                .foregroundStyle(session.state == "failed" ? .red : .primary)
                            Text(String(format: "%.2f秒 · %d片 · %d帧", Double(session.frames) / 16000, session.chunks, session.frames))
                            Spacer()
                            if session.state != "receiving" { Button("回放") { model.play(session) } }
                        }
                        if let output = model.playback.first(where: { $0.sessionID == session.sessionID }) {
                            Text(output.state == "drained" ? "尾音已播完" : output.state == "failed" ? "实时输出失败：\(output.error ?? "未知错误")" : output.state == "draining" ? "上传已完成 · 正在播放尾音" : output.state == "buffering" ? "输出准备中" : "正在送往系统输入")
                                .foregroundStyle(output.state == "failed" ? .red : .secondary)
                            Text(String(format: "已播 %.2f秒 · 播放排队峰值 %.2f秒 · 欠载 %d次", Double(output.playedFrames) / 16000, Double(output.queueHighWaterFrames) / 16000, output.underrunEpisodes)).font(.caption)
                        }
                        Text(session.sessionID.prefix(8)).font(.caption.monospaced())
                        Text(String(format: "建会话至首片 %.0fms · 最大接收间隔 %.0fms · 最大排队 %.2fs", session.firstChunkWaitMS ?? 0, session.maxGapMS, Double(session.queueHighWaterFrames) / 16000)).font(.caption)
                        if let error = session.error { Text(error).foregroundStyle(.red) }
                    }.padding(.vertical, 4)
                }
                }
            }.padding(24).frame(minWidth: 620, minHeight: detailsOpen ? 700 : 340)
            .toolbar { Button("设置") { settingsOpen = true } }
            .sheet(isPresented: $settingsOpen) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("设置").font(.title2.bold())
                    Toggle("由手表自动控制 Codex 听写（实验）", isOn: $linkDictation)
                        .disabled(model.prepared)
                    if linkDictation {
                        Text("自动控制依赖 Codex 的听写快捷键。请观察 Codex 是否开始听写。")
                            .font(.callout).foregroundStyle(.secondary)
                        Toggle("手表开始时切回 Codex", isOn: $bringForward).disabled(model.prepared)
                        Picker("Codex 听写快捷键", selection: $option) {
                            ForEach(["⇧⌘D", "⌃⌥D"], id: \.self) { Text($0) }
                        }.disabled(model.prepared)
                        Button("授权发送听写快捷键…") { DictationShortcut.requestPermission() }
                    }
                    Button("完成") { settingsOpen = false }
                }.padding(24)
            }
            .alert("恢复原麦克风？", isPresented: $confirmExit) {
                Button("恢复原麦克风") { model.exitMode() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("如果 Codex 还在听写，请先停止。确认后，Mac 将切回使用手表前的输入。")
            }
        }
    }
}

@main enum Launcher {
    static func main() throws {
        if CommandLine.arguments.contains("--headless") {
            let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AUMIC_ROOT"] ?? (Bundle.main.object(forInfoDictionaryKey: "AuMicRoot") as? String) ?? FileManager.default.currentDirectoryPath)
            let settings = try JSONDecoder().decode(LocalSettings.self, from: Data(contentsOf: root.appendingPathComponent(".local/config.json")))
            let outputUID = try? String(contentsOf: root.appendingPathComponent(".local/output-device.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            let server = try HTTPServer(host: settings.host, port: settings.port, token: settings.token, directory: root.appendingPathComponent(".local/recordings"), outputUID: outputUID) { message, _, _ in
                if !message.isEmpty { print(message) }
            }
            server.start()
            withExtendedLifetime(server) { dispatchMain() }
        } else { AuMicReceiverApp.main() }
    }
}
