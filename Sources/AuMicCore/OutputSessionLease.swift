import Foundation

/// Serial output admission is independent of upload completion. A lease survives
/// draining; only the current session's actual terminal playback can release it.
public struct OutputSessionLease: Sendable {
    public enum PlaybackState: String, Sendable {
        case buffering, playing, draining, drained, failed
    }
    public private(set) var currentID: String?
    public init() {}
    public mutating func reserve(id: String) throws {
        guard currentID == nil else { throw ProtocolFailure(409, "上一段尾音尚未播完，请等待播放完成后重新开始") }
        currentID = id
    }
    public mutating func observe(id: String, state: PlaybackState) {
        guard currentID == id else { return }
        if state == .drained || state == .failed { currentID = nil }
    }
}
