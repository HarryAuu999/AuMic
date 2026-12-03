import Foundation

/// Queue-confined, explicitly armed. A posted toggle is an intent, never a ready acknowledgement.
public final class DictationLink {
    public enum State: String, Sendable { case disabled, armed, starting, requested, draining, stopping, ended, uncertain }
    public private(set) var state: State = .disabled
    public private(set) var sessionID: String?
    public private(set) var detail = "联动未启用"
    private let beforeStart: () throws -> Void
    private let startToggle: () throws -> Void
    private let stopToggle: () throws -> Void
    private var uploadedBeforeStart = false
    public init(beforeStart: @escaping () throws -> Void = {}, start: @escaping () throws -> Void, stop: @escaping () throws -> Void) {
        self.beforeStart = beforeStart
        self.startToggle = start
        self.stopToggle = stop
    }
    public convenience init(beforeStart: @escaping () throws -> Void = {}, toggle: @escaping () throws -> Void) {
        self.init(beforeStart: beforeStart, start: toggle, stop: toggle)
    }
    public func arm() throws {
        guard ![.starting, .requested, .draining, .stopping].contains(state) else { throw ProtocolFailure(409, "请先停止手表并等待尾音") }
        state = .armed; sessionID = nil; detail = "已启用手表听写；等待开始"
    }
    public func start(id: String) throws {
        guard try requestStart(id: id) else { return }
        do { try beforeStart(); try startToggle(); didStart(id: id) }
        catch { didStart(id: id, error: error.localizedDescription); throw error }
    }
    public func requestStart(id: String) throws -> Bool {
        if state == .disabled { return false }
        if sessionID == id {
            guard state != .uncertain else { throw ProtocolFailure(409, detail) }
            return false
        }
        guard state == .armed || state == .ended else { throw ProtocolFailure(409, "联动需人工复位：确认Codex听写关闭后重新启用") }
        sessionID = id
        uploadedBeforeStart = false
        state = .starting; detail = "正在启动 Codex 听写"
        return true
    }
    public func didStart(id: String, error: String? = nil, confirmed: Bool = false) {
        guard sessionID == id, state == .starting else { return }
        if let error {
            state = .uncertain; detail = "开始失败或结果不确定：\(error)；请人工确认并复位"
        } else if uploadedBeforeStart {
            state = .draining; detail = "正在等待尾音播完，尚未发送结束快捷键"
        } else {
            state = .requested
            detail = confirmed ? "Codex 正在读取手表声音" : "开始快捷键已发送；Codex是否就绪需看屏幕确认"
        }
    }
    public func uploaded(id: String) {
        if sessionID == id, state == .starting { uploadedBeforeStart = true; return }
        guard sessionID == id, state == .requested else { return }
        state = .draining; detail = "正在等待尾音播完，尚未发送结束快捷键"
    }
    public func drained(id: String) {
        guard requestStop(id: id) else { return }
        do { try stopToggle(); didStop(id: id) }
        catch { didStop(id: id, error: error.localizedDescription) }
    }
    public func requestStop(id: String) -> Bool {
        guard sessionID == id, state == .draining else { return false }
        state = .stopping; detail = "尾音已播完，正在发送结束快捷键"
        return true
    }
    public func didStop(id: String, error: String? = nil, confirmed: Bool = false) {
        guard sessionID == id, state == .stopping else { return }
        if let error {
            state = .uncertain; detail = "结束失败或结果不确定：\(error)；请手动结束听写并复位"
        } else {
            state = .ended
            detail = confirmed ? "已结束听写" : "尾音已播完；结束快捷键已发送，实际听写结果待确认"
        }
    }
    public func failed(id: String) {
        guard sessionID == id, [.starting, .requested, .draining, .stopping].contains(state) else { return }
        state = .uncertain; detail = "音频会话失败；未发送猜测性结束按键，请手动检查听写并复位"
    }
}
