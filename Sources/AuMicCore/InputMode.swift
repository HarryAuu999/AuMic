import Foundation

/// Confined to the receiver queue. Persist intent before touching the system device.
public final class InputMode {
    let journal: URL
    let target: String
    let current: () throws -> String
    let select: (String) throws -> Void
    public init(journal: URL, target: String, current: @escaping () throws -> String, select: @escaping (String) throws -> Void) {
        self.journal = journal
        self.target = target
        self.current = current
        self.select = select
    }
    public var pending: Bool { FileManager.default.fileExists(atPath: journal.path) }
    public func prepare() throws {
        guard !pending else { throw ProtocolFailure(409, "请先处理已有的输入恢复记录") }
        let previous = try current()
        try JSONEncoder().encode(previous).write(to: journal, options: [.atomic])
        do {
            if previous != target { try select(target) }
            guard try current() == target else { throw ProtocolFailure(503, "输入切换未生效") }
        } catch {
            try restore()
            throw error
        }
    }
    public func restore() throws {
        guard pending else { return }
        let previous = try JSONDecoder().decode(String.self, from: Data(contentsOf: journal))
        if try current() == target, previous != target {
            try select(previous)
            guard try current() == previous else { throw ProtocolFailure(503, "请重新连接原麦克风，或手动选择输入后重试") }
        }
        try FileManager.default.removeItem(at: journal)
    }
}
