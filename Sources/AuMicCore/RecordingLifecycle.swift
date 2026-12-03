import Foundation

/// Identifies a recording run across suspension points. A cancelled run can never
/// re-enter finishing or overwrite the next run's UI when an await returns late.
public struct RecordingLifecycle: Sendable {
    public enum Phase: String, Sendable {
        case idle = "待开始", connecting = "连接中", recording = "采集中"
        case finishing = "正在确认尾音", failed = "失败"
    }
    public private(set) var phase: Phase = .idle
    public private(set) var run: UUID?
    private var audioActivationRun: UUID?
    public init() {}
    public var canInterruptInput: Bool { phase == .connecting || phase == .recording }
    public var isActivatingAudio: Bool { audioActivationRun != nil }
    public mutating func begin() -> UUID? {
        guard !isActivatingAudio, phase == .idle || phase == .failed else { return nil }
        let id = UUID(); run = id; phase = .connecting; return id
    }
    public func isCurrent(_ id: UUID) -> Bool { run == id }
    public mutating func beginAudioActivation(run id: UUID) -> Bool {
        guard isCurrent(id), phase == .connecting, !isActivatingAudio else { return false }
        audioActivationRun = id
        return true
    }
    /// An activation that completed after cancellation must release the system audio session.
    public mutating func endAudioActivation(run id: UUID) -> Bool {
        guard audioActivationRun == id else { return false }
        audioActivationRun = nil
        return !isCurrent(id)
    }
    @discardableResult public mutating func move(to next: Phase, run id: UUID) -> Bool {
        guard run == id else { return false }
        let allowed: Bool
        switch (phase, next) {
        case (.connecting, .recording), (.recording, .finishing), (.finishing, .idle): allowed = true
        default: allowed = false
        }
        guard allowed else { return false }
        phase = next
        if next == .idle { run = nil }
        return true
    }
    public mutating func fail() { run = nil; phase = .failed }
    public mutating func cancel() { run = nil; phase = .idle }
}

/// Normal startup/category notifications do not imply that captured PCM changed.
public enum CaptureConfiguration {
    public static func requiresRestart(isRunning: Bool, expectedRate: Double, expectedChannels: UInt32,
                                       actualRate: Double, actualChannels: UInt32) -> Bool {
        !isRunning || expectedRate != actualRate || expectedChannels != actualChannels
    }
}

/// Shared limits preserve the PCM protocol and bound buffering and waits in each stage.
public enum CaptureLimits {
    public static let sampleRate = 16_000
    public static let queuedAudioSeconds = 3
    public static let queuedFrames = sampleRate * queuedAudioSeconds
    public static let microphoneIdleSeconds = 3
    public static let bluetoothHandshakeSeconds = 12
    public static let bluetoothProgressSeconds = 4
    public static let finishingSeconds = 8
    public static let httpRequestSeconds = 2
    public static let httpResourceSeconds = 3
    public static let httpReceiveSeconds = 5
    public static let receiverIdleSeconds = 10
}
