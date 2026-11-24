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
        if pending { route = "上次输入尚待恢复，请确认听写已关闭并退出模式" }
        do {
            let settings = try JSONDecoder().decode(LocalSettings.self, from: Data(contentsOf: root.appendingPathComponent(".local/config.json")))
            address = "http://\(settings.host):\(settings.port)"
            outputUID = InputDevices.sendUID
            server = try HTTPServer(host: settings.host, port: settings.port, token: settings.token, directory: root.appendingPathComponent(".local/recordings"), outputUID: outputUID, managed: true, modeUpdate: { [weak self] text, prepared, pending in
                Task { @MainActor in self?.route = text; self?.prepared = prepared; self?.pending = pending }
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
            route = "已退出 Watch 麦克风模式"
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
        alert.messageText = "先恢复 Mac 输入"
        alert.informativeText = "请回到接收端，停止手表录音并确认听写关闭，然后点“退出并恢复输入”。"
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
    var body: some Scene {
        WindowGroup("AuMic") {
            VStack(alignment: .leading, spacing: 14) {
                Text("AuMic 接收端").font(.largeTitle.bold())
                GroupBox("Watch 麦克风") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.route)
                        Toggle("联动 Codex 听写", isOn: $linkDictation).disabled(model.prepared)
                        Toggle("手表开始时切回 Codex（实验）", isOn: $bringForward).disabled(model.prepared || !linkDictation)
                        Picker("Codex 前台听写快捷键", selection: $option) {
                            ForEach(["⇧⌘D", "⌃⌥D"], id: \.self) { Text($0) }
                        }.disabled(model.prepared || !linkDictation)
                        Text(linkDictation && bringForward ? "请先打开目标对话，保持听写关闭。看到原对话开始听写后再讲话。" : linkDictation ? "确认 Codex 听写已关闭。启用后点回输入框，再用手表开始。自定义按键需与 Codex 设置一致。" : "仅准备音频输入。")
                        HStack {
                            Button(model.prepared ? "确认听写关闭，准备下一轮" : "启用 Watch 麦克风") { model.prepare(option, linkDictation: linkDictation, bringForward: bringForward) }.disabled(model.prepared && !linkDictation)
                            Button("退出并恢复输入") { confirmExit = true }.disabled(!model.pending)
                            Button("首次授权…") { DictationShortcut.requestPermission() }
                        }
                    }
                }.alert("确认 Codex 听写已关闭？", isPresented: $confirmExit) {
                    Button("已关闭，恢复输入") { model.exitMode() }
                    Button("取消", role: .cancel) {}
                } message: { Text("录音和尾音结束后，恢复启用前的麦克风。") }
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
            }.padding(20).frame(minWidth: 680, minHeight: 440)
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
