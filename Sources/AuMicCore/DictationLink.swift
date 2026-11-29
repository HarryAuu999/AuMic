import Foundation

/// Queue-confined, explicitly armed. A posted toggle is an intent, never a ready acknowledgement.
public final class DictationLink {
    public enum State: String { case disabled, armed, requested, draining, ended, uncertain }
    public private(set) var state: State = .disabled
    public private(set) var sessionID: String?
    public private(set) var detail = "联动未启用"
    private let beforeStart: () throws -> Void
    private let toggle: () throws -> Void
    public init(beforeStart: @escaping () throws -> Void = {}, toggle: @escaping () throws -> Void) {
        self.beforeStart = beforeStart
        self.toggle = toggle
    }
    public func arm() throws {
        guard state != .requested && state != .draining else { throw ProtocolFailure(409, "请先停止手表并等待尾音") }
        state = .armed; sessionID = nil; detail = "已启用手表听写；等待开始"
    }
    public func start(id: String) throws {
        if state == .disabled { return }
        if sessionID == id {
            guard state == .requested || state == .draining || state == .ended else { throw ProtocolFailure(409, detail) }
            return
        }
        guard state == .armed || state == .ended else { throw ProtocolFailure(409, "联动需人工复位：确认Codex听写关闭后重新启用") }
        sessionID = id
        // Set uncertainty BEFORE invoking a side effect; never retry an ambiguous toggle.
        state = .uncertain
        do { try beforeStart(); try toggle(); state = .requested; detail = "开始快捷键已发送；Codex是否就绪需看屏幕确认" }
        catch { detail = "开始失败或结果不确定：\(error.localizedDescription)；请人工确认并复位"; throw error }
    }
    public func uploaded(id: String) {
        guard sessionID == id, state == .requested else { return }
        state = .draining; detail = "正在等待尾音播完，尚未发送结束快捷键"
    }
    public func drained(id: String) {
        guard sessionID == id, state == .draining else { return }
        state = .uncertain
        do { try toggle(); state = .ended; detail = "尾音已播完；结束快捷键已发送，实际听写结果待确认" }
        catch { detail = "结束失败或结果不确定：\(error.localizedDescription)；请手动结束听写并复位" }
    }
    public func failed(id: String) {
        guard sessionID == id, state == .requested || state == .draining else { return }
        state = .uncertain; detail = "音频会话失败；未发送猜测性结束按键，请手动检查听写并复位"
    }
}
