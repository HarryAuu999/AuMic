import Foundation
import Network
import AuMicCore

/// Listener, connection parsers and store are confined to this queue.
final class HTTPServer: @unchecked Sendable {
    // Sendability is limited to this queue-owned Network.framework adapter; audio code uses actors/value copies.
    private let queue = DispatchQueue(label: "AuMic.receiver")
    private var listener: NWListener?
    private var timer: DispatchSourceTimer?
    private var connections: [UUID: NWConnection] = [:]
    private var shortcut = "⇧⌘D"
    private var bringForward = false
    private lazy var link = makeLink()
    private func makeLink() -> DictationLink {
        DictationLink(beforeStart: { [unowned self] in
            if self.bringForward { try DictationShortcut.activateExistingTarget() }
        }, toggle: { [unowned self] in try DictationShortcut.postToggle(option: self.shortcut) })
    }
    private let mode: InputMode
    private let managed: Bool
    private var startedSessions = Set<String>()
    private var prepared = false
    private var audioOnly = false
    private var listening = false
    private var feedback = ""
    private let modeUpdate: @Sendable (String, Bool, Bool, Bool, String, String, String) -> Void
    private let bluetooth = BLEAudioReceiver()
    private let store: SessionStore
    private let live: LiveOutputs?
    private let playbackFile: URL
    private let token: String
    private let host: String
    private let port: UInt16
    private let update: @Sendable (String, [SessionSnapshot], [PlaybackSnapshot]) -> Void
    init(host: String, port: UInt16, token: String, directory: URL, outputUID: String? = nil, managed: Bool = false, modeUpdate: @escaping @Sendable (String, Bool, Bool, Bool, String, String, String) -> Void = { _,_,_,_,_,_,_ in }, update: @escaping @Sendable (String, [SessionSnapshot], [PlaybackSnapshot]) -> Void) throws {
        self.managed = managed
        self.modeUpdate = modeUpdate
        mode = InputMode(journal: directory.deletingLastPathComponent().appendingPathComponent("input-recovery.json"), target: InputDevices.inputUID, current: InputDevices.current, select: InputDevices.select)
        self.host = host; self.port = port; self.token = token; self.update = update
        let outputs = outputUID.map { LiveOutputs(deviceUID: $0) }
        live = outputs; playbackFile = directory.deletingLastPathComponent().appendingPathComponent("playback-status.json")
        store = try SessionStore(directory: directory, consumerFactory: outputs.map { outputs in { try outputs.create(id: $0) } })
    }
    private var busy: Bool {
        store.snapshots.contains { $0.state == "receiving" } ||
        (live?.snapshots.contains { !["drained", "failed"].contains($0.state) } ?? false)
    }
    func prepare(option: String, linkDictation: Bool, bringForward: Bool) {
        queue.async { [self] in
            do {
                guard live?.deviceUID == InputDevices.sendUID else { throw ProtocolFailure(503, "请检查监听地址及实时输出配置") }
                guard !linkDictation || DictationShortcut.trusted else { throw ProtocolFailure(403, "请在设置中授权发送听写快捷键") }
                guard !busy else { throw ProtocolFailure(409, "请先停止录音并等待尾音") }
                _ = try InputDevices.resolve(InputDevices.sendUID)
                if prepared {
                    guard try InputDevices.current() == InputDevices.inputUID else { throw ProtocolFailure(409, "Mac 输入已改变，请先点“恢复原麦克风”") }
                } else { try mode.prepare() }
                prepared = true
                self.bringForward = bringForward && linkDictation
                shortcut = option
                audioOnly = !linkDictation
                if linkDictation { try link.arm() }
                bluetooth.start(server: self, queue: queue, token: token)
                feedback = ""
            } catch { feedback = error.localizedDescription }
            publish(nil)
        }
    }
    func exitMode() {
        queue.async { [self] in
            guard !busy else { feedback = "请先停止录音并等待尾音"; publish(nil); return }
            do {
                try mode.restore()
                bluetooth.stop()
                prepared = false
                audioOnly = false
                link = makeLink()
                feedback = "已停用手表麦克风"
            } catch { feedback = error.localizedDescription }
            publish(nil)
        }
    }
    func start() {
        queue.async { [self] in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            timer.setEventHandler { [weak self] in self?.store.expire(); self?.publish(nil) }
            self.timer = timer; timer.resume()
            do {
                let parameters = NWParameters.tcp
                let listener: NWListener
                if host.hasSuffix(".local") {
                    parameters.requiredInterfaceType = .wifi
                    listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
                } else {
                    // Preserve explicit IP bindings, including loopback-only tests.
                    parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
                    listener = try NWListener(using: parameters)
                }
                self.listener = listener
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    if case .ready = state { self.listening = true } else { self.listening = false }
                    switch state {
                    case .ready: self.publish("正在监听 \(self.host):\(self.port) · HTTP测试版")
                    case .failed(let error): self.publish("监听失败：\(error.localizedDescription)")
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                listener.start(queue: queue)
            } catch { publish("服务失败：\(error.localizedDescription)") }
        }
    }
    func stop() {
        queue.async { [self] in
            bluetooth.stop()
            timer?.cancel(); timer = nil; listener?.cancel(); listener = nil
            connections.values.forEach { $0.cancel() }; connections.removeAll()
            store.expire(all: true); publish("服务已停止")
        }
    }
    // The upper label owns mode feedback; the lower label retains receiver events only.
    static func receiverEvent(_ message: String?, managed: Bool, link: DictationLink) -> String {
        if managed || link.state == .disabled { return message ?? "" }
        return [message, link.detail].compactMap { $0 }.joined(separator: " · ")
    }
    @discardableResult private func publish(_ message: String?) -> [PlaybackSnapshot] {
        let playback = live?.snapshots ?? []
        for item in playback where item.state == "failed" { store.fail(id: item.sessionID, reason: item.error ?? "实时输出失败"); link.failed(id: item.sessionID) }
        if let data = try? JSONEncoder().encode(playback) { try? data.write(to: playbackFile, options: .atomic) }
        for item in store.snapshots where item.state == "failed" { link.failed(id: item.sessionID) }
        for item in playback where item.state == "drained" { link.drained(id: item.sessionID) }
        bluetooth.poll(sessions: store.snapshots, playback: playback, link: link)
        let control = ["state": link.state.rawValue, "sessionID": link.sessionID ?? "", "detail": link.detail]
        if let data = try? JSONEncoder().encode(control) { try? data.write(to: playbackFile.deletingLastPathComponent().appendingPathComponent("dictation-link-status.json"), options: .atomic) }
        if managed {
            let uid = (try? InputDevices.current()) ?? "未知"
            let state = prepared ? link.detail : mode.pending ? "有待恢复的输入，请先结束听写" : "尚未启用"
            modeUpdate([feedback, listening ? "Wi-Fi 在线" : "Wi-Fi 离线", bluetooth.message, "输入 " + uid, state].filter { !$0.isEmpty }.joined(separator: " · "), prepared, mode.pending, timer != nil, uid, link.state.rawValue, feedback)
        }
        update(Self.receiverEvent(message, managed: managed, link: link), store.snapshots, playback)
        return playback
    }
    private func accept(_ connection: NWConnection) {
        guard connections.count < 16 else { connection.cancel(); return }
        let id = UUID(); connections[id] = connection
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, let connection = self.connections.removeValue(forKey: id) else { return }
            connection.cancel()
        }
        receive(connection, id: id, parser: HTTPRequestParser())
    }
    private func receive(_ connection: NWConnection, id: UUID, parser: HTTPRequestParser) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            var parser = parser
            do {
                if let data, let request = try parser.append(data) {
                    let response = try self.route(request)
                    self.respond(connection, id: id, status: 200, body: response); return
                }
                if complete || error != nil { self.connections.removeValue(forKey: id); connection.cancel(); return }
                self.receive(connection, id: id, parser: parser)
            } catch let failure as ProtocolFailure {
                self.respond(connection, id: id, status: failure.status, body: self.jsonError(failure.message))
            } catch {
                self.store.expire(all: true)
                self.respond(connection, id: id, status: 500, body: self.jsonError("接收或磁盘操作失败"))
                self.publish("接收失败：\(error.localizedDescription)")
            }
        }
    }
    private func route(_ r: HTTPRequest) throws -> Data {
        let encoder = JSONEncoder()
        if r.method == "GET", r.path == "/health" {
            let challenge = r.headers[Health.addressChallengeHeader.lowercased()].flatMap(UUID.init(uuidString:))
            publish("收到健康检查 · \(Date().formatted(date: .omitted, time: .standard))")
            return try encoder.encode(Health(available: true, addressProof: challenge.map { Health.proveAddress($0, token: token) }))
        }
        guard r.headers["authorization"] == "Bearer \(token)" else { throw ProtocolFailure(401, "认证失败，请重新准备Watch配置") }
        guard r.method == "POST" else { throw ProtocolFailure(405, "需要POST") }
        let parts = r.path.split(separator: "/").map(String.init)
        let decoder = JSONDecoder()
        if parts == ["v1", "sessions"] {
            guard let key = r.headers["idempotency-key"], let spec = try? decoder.decode(AudioSpec.self, from: r.body) else { throw ProtocolFailure(400, "会话参数无效") }
            let result = try createSession(key: key, spec: spec)
            return try encoder.encode(result)
        }
        guard parts.count >= 4, parts[0] == "v1", parts[1] == "sessions", UUID(uuidString: parts[2]) != nil else { throw ProtocolFailure(404, "路径不存在") }
        if parts.count == 5, parts[3] == "chunks", let sequence = Int(parts[4]),
           let start = Int(r.headers["x-start-frame"] ?? ""), let frames = Int(r.headers["x-frame-count"] ?? "") {
            let result = try store.append(id: parts[2], sequence: sequence, start: start, frames: frames, body: r.body, queueFrames: Int(r.headers["x-queue-frames"] ?? "0") ?? -1)
            publish("正在接收音频")
            return try encoder.encode(result)
        }
        if parts.count == 4, parts[3] == "stop", let stop = try? decoder.decode(StopRequest.self, from: r.body) {
            let id = parts[2]
            let result = try store.stop(id: id, request: stop)
            link.uploaded(id: id)
            let playback = publish("接收完成，WAV已保存")
            if r.headers["x-wait-for-playback"] == "1", live != nil {
                let output = playback.first { $0.sessionID == id }
                if output?.state == "failed", let error = output?.error {
                    throw ProtocolFailure(503, error)
                }
                if link.sessionID == id, link.state == .uncertain { throw ProtocolFailure(409, link.detail) }
                return try encoder.encode(Acknowledgement(ack: result.ack, totalFrames: result.totalFrames,
                                                           complete: output?.state == "drained"))
            }
            return try encoder.encode(result)
        }
        throw ProtocolFailure(400, "请求参数无效")
    }
    func beginBLE() throws -> (id: String, recording: BLEAudioRecording) {
        guard link.state != .uncertain else { throw ProtocolFailure(409, link.detail) }
        let id = try createSession(key: UUID().uuidString, spec: AudioSpec(), startDictation: false).sessionID
        let sink = BLESessionSink(store: store, id: id) { [weak self] in
            guard let self else { throw ProtocolFailure(503, "Mac 接收服务已停止") }
            try self.link.start(id: id)
        }
        return (id, BLEAudioRecording(file: store.directory.appendingPathComponent(id + ".wav"), sink: sink))
    }

    func uploadedBLE(id: String) { link.uploaded(id: id) }

    func abortBLE(id: String, reason: String) {
        store.fail(id: id, reason: reason)
        link.failed(id: id)
    }

    private func createSession(key: String, spec: AudioSpec, startDictation: Bool = true) throws -> SessionCreated {
        guard !managed || (prepared && (audioOnly || link.state != .disabled)) else { throw ProtocolFailure(409, "请先在Mac启用Watch麦克风") }
        let result = try store.create(key: key, spec: spec)
        if startedSessions.contains(result.sessionID) {
            if let snapshot = store.snapshots.first(where: { $0.sessionID == result.sessionID }), snapshot.state == "failed" {
                throw ProtocolFailure(409, snapshot.error ?? "会话已失败")
            }
            return result
        }
        startedSessions.insert(result.sessionID)
        do {
            if startDictation { try link.start(id: result.sessionID) }
        }
        catch { store.fail(id: result.sessionID, reason: error.localizedDescription); publish(nil); throw error }
        publish("会话已创建，等待音频")
        return result
    }

    private func jsonError(_ message: String) -> Data { (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data() }
    private func respond(_ connection: NWConnection, id: UUID, status: Int, body: Data) {
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { [weak self] _ in
            self?.connections.removeValue(forKey: id); connection.cancel()
        })
    }
}
