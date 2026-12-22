import Foundation
import Darwin

/// Confined to the receiver queue. Persist intent before touching the system device.
public final class InputMode {
    public enum PreparationStep: String {
        case journal = "input_journal_written"
        case watcher = "input_recovery_watcher_armed"
        case selection = "input_selection_written"
        case readback = "input_selection_verified"
    }

    private struct Record: Codable {
        let generation: UUID
        let previous: String
        let target: String
        var awaitingSelection: Bool? = nil
    }
    let journal: URL
    public let target: String
    let current: () throws -> String
    let select: (String) throws -> Void
    private let beforeSwitch: (UUID) throws -> Void
    private let afterRecovery: () -> Void
    public init(journal: URL, target: String, current: @escaping () throws -> String, select: @escaping (String) throws -> Void,
                beforeSwitch: @escaping (UUID) throws -> Void = { _ in }, afterRecovery: @escaping () -> Void = {}) {
        self.journal = journal
        self.target = target
        self.current = current
        self.select = select
        self.beforeSwitch = beforeSwitch
        self.afterRecovery = afterRecovery
    }
    public var pending: Bool { FileManager.default.fileExists(atPath: journal.path) }
    // A cancelled, unconfirmed selection must not block quit or a fresh prepare.
    // Keep its target and original on disk until a device event or a newer intent.
    private var deferred: URL { journal.appendingPathExtension("late") }
    public func recoverLateSelection() throws {
        guard FileManager.default.fileExists(atPath: deferred.path) else { return }
        try locked { try reconcileDeferred() }
    }
    private func reconcileDeferred() throws {
        guard !pending, FileManager.default.fileExists(atPath: deferred.path) else { return }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: deferred))
        let input = try current()
        guard input != record.previous else { return }
        guard input == record.target else {
            try FileManager.default.removeItem(at: deferred)
            return
        }
        try FileManager.default.moveItem(at: deferred, to: journal)
        try restoreLocked(generation: record.generation)
    }
    public func currentInput() throws -> String { try current() }
    public func prepare(measure: ((PreparationStep, ContinuousClock.Instant) -> Void)? = nil) throws {
        let admissionStarted = ContinuousClock.now
        try locked {
            try reconcileDeferred()
            guard !pending else { throw ProtocolFailure(409, "请先处理已有的输入恢复记录") }
            var record = Record(generation: UUID(), previous: try current(), target: target)
            record.awaitingSelection = record.previous != target
            var accepted = false
            try JSONEncoder().encode(record).write(to: journal, options: [.atomic])
            measure?(.journal, admissionStarted)
            do {
                if record.previous != target {
                    let watcherStarted = ContinuousClock.now
                    try beforeSwitch(record.generation)
                    measure?(.watcher, watcherStarted)
                    let selectionStarted = ContinuousClock.now
                    try select(target)
                    accepted = true
                    measure?(.selection, selectionStarted)
                }
                let readbackStarted = ContinuousClock.now
                let actual = try readUntilChanged(from: record.previous, to: target)
                guard actual == target else {
                    throw ProtocolFailure(503, "尚未确认切到手表麦克风，已保留原输入记录")
                }
                if accepted {
                    record.awaitingSelection = false
                    try JSONEncoder().encode(record).write(to: journal, options: [.atomic])
                }
                if FileManager.default.fileExists(atPath: deferred.path) {
                    try FileManager.default.removeItem(at: deferred)
                }
                measure?(.readback, readbackStarted)
            } catch {
                if !accepted || (try? current()) != record.previous {
                    try restoreLocked(generation: record.generation, rejected: !accepted)
                }
                throw error
            }
        }
    }
    private func readUntilChanged(from old: String, to expected: String) throws -> String {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        var actual = try current()
        while actual != expected, actual == old, ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.020)
            actual = try current()
        }
        return actual
    }
    public func requireTargetInput(message: String) throws {
        guard try current() == target else { throw ProtocolFailure(503, message) }
    }
    public func restore(generation: UUID? = nil, fallback: (Error) -> String? = { _ in nil },
                        destination: (String) -> String = { $0 }) throws {
        if generation == nil { try recoverLateSelection() }
        guard pending else { return }
        _ = try locked { try restoreLocked(generation: generation, fallback: fallback, destination: destination) }
    }

    public func relinquishIfInputChanged() throws -> Bool {
        guard pending else { return false }
        return try locked { try restoreLocked(generation: nil, onlyIfInputChanged: true) }
    }

    @discardableResult private func restoreLocked(generation: UUID?, rejected: Bool = false, onlyIfInputChanged: Bool = false,
                                                       fallback: (Error) -> String? = { _ in nil },
                                                       destination: (String) -> String = { $0 }) throws -> Bool {
        guard pending else { return false }
        let data = try Data(contentsOf: journal)
        let record = try? JSONDecoder().decode(Record.self, from: data)
        if let generation, record?.generation != generation { return false }
        let saved = try record?.previous ?? JSONDecoder().decode(String.self, from: data)
        let switchedTo = record?.target ?? target // Compatibility with the old string-only record.
        let observed = try current()
        if !rejected, record?.awaitingSelection == true, observed == saved {
            // An accepted write may still arrive. Seeing the original is not a manual change.
            if onlyIfInputChanged { return false }
            // Only a close/restart, never a passive snapshot, may park this intent.
            try data.write(to: deferred, options: .atomic)
            try FileManager.default.removeItem(at: journal)
            afterRecovery()
            return true
        }
        if observed == switchedTo {
            guard !onlyIfInputChanged else { return false }
            var previous = destination(saved)
            if previous != switchedTo {
                do { try select(previous) }
                catch {
                    guard let alternative = fallback(error), alternative != previous,
                          alternative != switchedTo, try current() == switchedTo else { throw error }
                    previous = alternative
                    try select(previous)
                }
                // Core Audio can apply a selection asynchronously. Wait for readback
                // without repeating the write or dropping the recovery record early.
                let actual = try readUntilChanged(from: switchedTo, to: previous)
                guard actual == previous else { throw ProtocolFailure(503, "请重新连接原麦克风，或手动选择输入后重试") }
            }
        }
        try FileManager.default.removeItem(at: journal)
        afterRecovery()
        return true
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        let descriptor = open(journal.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ProtocolFailure(503, "无法锁定麦克风恢复记录") }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw ProtocolFailure(503, "无法锁定麦克风恢复记录") }
        }
        return try body()
    }
}
