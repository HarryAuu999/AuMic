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
    public func currentInput() throws -> String { try current() }
    public func prepare(measure: ((PreparationStep, ContinuousClock.Instant) -> Void)? = nil) throws {
        let admissionStarted = ContinuousClock.now
        try locked {
            guard !pending else { throw ProtocolFailure(409, "请先处理已有的输入恢复记录") }
            let record = Record(generation: UUID(), previous: try current(), target: target)
            try JSONEncoder().encode(record).write(to: journal, options: [.atomic])
            measure?(.journal, admissionStarted)
            do {
                if record.previous != target {
                    let watcherStarted = ContinuousClock.now
                    try beforeSwitch(record.generation)
                    measure?(.watcher, watcherStarted)
                    let selectionStarted = ContinuousClock.now
                    try select(target)
                    measure?(.selection, selectionStarted)
                }
                let readbackStarted = ContinuousClock.now
                try requireTargetInput(message: "输入切换未生效")
                measure?(.readback, readbackStarted)
            } catch {
                try restoreLocked(generation: record.generation)
                throw error
            }
        }
    }
    public func requireTargetInput(message: String) throws {
        guard try current() == target else { throw ProtocolFailure(503, message) }
    }
    public func restore(generation: UUID? = nil, fallback: (Error) -> String? = { _ in nil },
                        destination: (String) -> String = { $0 }) throws {
        guard pending else { return }
        _ = try locked { try restoreLocked(generation: generation, fallback: fallback, destination: destination) }
    }

    public func relinquishIfInputChanged() throws -> Bool {
        guard pending else { return false }
        return try locked { try restoreLocked(generation: nil, onlyIfInputChanged: true) }
    }

    @discardableResult private func restoreLocked(generation: UUID?, onlyIfInputChanged: Bool = false,
                                                       fallback: (Error) -> String? = { _ in nil },
                                                       destination: (String) -> String = { $0 }) throws -> Bool {
        guard pending else { return false }
        let data = try Data(contentsOf: journal)
        let record = try? JSONDecoder().decode(Record.self, from: data)
        if let generation, record?.generation != generation { return false }
        let saved = try record?.previous ?? JSONDecoder().decode(String.self, from: data)
        let switchedTo = record?.target ?? target // Compatibility with the old string-only record.
        if try current() == switchedTo {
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
                let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
                var actual = try current()
                while actual == switchedTo, ContinuousClock.now < deadline {
                    Thread.sleep(forTimeInterval: 0.020)
                    actual = try current()
                }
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
