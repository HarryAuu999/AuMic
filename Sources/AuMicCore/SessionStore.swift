import Foundation
import CryptoKit

/// A serial consumer boundary for M2: append must return after consuming/copying PCM.
public protocol PCMConsumer: AnyObject {
    func append(_ chunk: PCMChunk) throws
    /// End input once. A live consumer may still be draining after this returns.
    func finish() throws
    /// Abort an incomplete stream; never report its playback as successful.
    func cancel()
}
public final class WAVConsumer: PCMConsumer {
    private let handle: FileHandle
    private var byteCount = 0
    private var ended = false
    public init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: Self.header(bytes: 0)) else { throw ProtocolFailure(500, "无法创建WAV") }
        handle = try FileHandle(forWritingTo: url); try handle.seekToEnd()
    }
    public func append(_ chunk: PCMChunk) throws { guard !ended else { throw ProtocolFailure(409, "WAV输入已结束") }; try handle.seekToEnd(); try handle.write(contentsOf: chunk.data); byteCount += chunk.data.count }
    public func flush() throws { try handle.seek(toOffset: 0); try handle.write(contentsOf: Self.header(bytes: byteCount)); try handle.synchronize() }
    public func finish() throws { guard !ended else { return }; try flush(); try handle.close(); ended = true }
    public func cancel() { try? finish() }
    deinit { try? handle.close() }
    public static func header(bytes: Int) -> Data {
        var data = Data()
        func tag(_ s: String) { data.append(contentsOf: s.utf8) }
        func u16(_ n: UInt16) { var v = n.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        func u32(_ n: UInt32) { var v = n.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        tag("RIFF"); u32(UInt32(bytes + 36)); tag("WAVEfmt "); u32(16); u16(1); u16(1)
        u32(16000); u32(32000); u16(2); u16(16); tag("data"); u32(UInt32(bytes)); return data
    }
}
public struct SessionSnapshot: Codable, Sendable {
    public let sessionID: String
    public let createdAt: Date
    public var state: String
    public var frames: Int = 0
    public var chunks: Int = 0
    public var firstChunkWaitMS: Double?
    public var lastGapMS: Double?
    public var maxGapMS: Double = 0
    public var queueHighWaterFrames: Int = 0
    public var error: String?
    public var file: String
}
/// All methods belong to the server's serial queue (no UI/audio callback access).
public final class SessionStore {
    private struct Receipt { let hash: SHA256.Digest; let start: Int; let frames: Int }
    private final class Session {
        let created = Date()
        var lastActivity = Date()
        var lastChunk: Date?
        var receipts: [Receipt] = []
        var snapshot: SessionSnapshot
        var sink: WAVConsumer?
        var consumer: (any PCMConsumer)?
        var stop: StopRequest?
        init(id: String, file: URL) throws {
            snapshot = SessionSnapshot(sessionID: id, createdAt: Date(), state: "receiving", file: file.path)
            sink = try WAVConsumer(url: file)
        }
    }
    public let directory: URL
    private var sessions: [String: Session] = [:]
    private var creationKeys: [String: String] = [:]
    private var activeID: String?
    private let consumerFactory: ((String) throws -> any PCMConsumer)?
    public init(directory: URL, consumerFactory: ((String) throws -> any PCMConsumer)? = nil) throws {
        self.directory = directory; self.consumerFactory = consumerFactory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A process restart never turns an unfinished recording into success.
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
            if var old = try? JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: file)), old.state == "receiving" {
                old.state = "failed"; old.error = "接收程序上次退出，会话未完成"
                try JSONEncoder().encode(old).write(to: file, options: .atomic)
            }
        }
    }
    public var snapshots: [SessionSnapshot] { sessions.values.map(\.snapshot).sorted { $0.createdAt < $1.createdAt } }
    public func create(key: String, spec: AudioSpec) throws -> SessionCreated {
        guard spec == AudioSpec(), UUID(uuidString: key) != nil else { throw ProtocolFailure(400, "需要PCM16LE/16000Hz/mono及UUID幂等键") }
        if let id = creationKeys[key] { return SessionCreated(sessionID: id) }
        guard activeID == nil else { throw ProtocolFailure(409, "已有录音会话，请先停止或等待超时") }
        guard sessions.count < 1000 else { throw ProtocolFailure(503, "会话达到上限，请重启接收程序") }
        let id = UUID().uuidString
        let session = try Session(id: id, file: directory.appendingPathComponent("\(id).partial.wav"))
        do { session.consumer = try consumerFactory?(id) } catch {
            try? session.sink?.finish()
            // Rejected output admission has captured no PCM; do not leave an orphan WAV.
            try? FileManager.default.removeItem(atPath: session.snapshot.file)
            throw error
        }
        sessions[id] = session; creationKeys[key] = id; activeID = id
        try persist(session); try event(session, type: "created"); return SessionCreated(sessionID: id)
    }
    public func append(id: String, sequence: Int, start: Int, frames: Int, body: Data, queueFrames: Int = 0) throws -> Acknowledgement {
        guard let s = sessions[id] else { throw ProtocolFailure(404, "会话不存在") }
        guard s.snapshot.state == "receiving" else { throw ProtocolFailure(409, "会话已结束，拒绝音频") }
        guard sequence >= 0, start >= 0, frames > 0, frames <= 16000, body.count == frames * 2,
              queueFrames >= 0, queueFrames <= 48000 else { throw ProtocolFailure(400, "音频帧数或长度无效") }
        let hash = SHA256.hash(data: body)
        if sequence < s.receipts.count {
            let r = s.receipts[sequence]
            guard r.hash == hash, r.start == start, r.frames == frames else { throw ProtocolFailure(409, "同序号音频内容冲突") }
            s.lastActivity = Date(); return ack(s)
        }
        guard sequence == s.receipts.count, start == s.snapshot.frames else { throw ProtocolFailure(409, "音频缺片或起始帧不连续") }
        guard s.snapshot.frames + frames <= (Int(UInt32.max) - 36) / 2 else { throw ProtocolFailure(413, "录音达到 WAV 文件大小上限") }
        let chunk = PCMChunk(sequence: sequence, startFrame: start, data: body)
        try s.sink!.append(chunk)
        // Keep partial WAV playable after a crash, not just after a successful stop.
        try s.sink!.flush()
        let now = Date()
        if let last = s.lastChunk {
            let gap = now.timeIntervalSince(last) * 1000
            s.snapshot.lastGapMS = gap; s.snapshot.maxGapMS = max(s.snapshot.maxGapMS, gap)
        } else { s.snapshot.firstChunkWaitMS = now.timeIntervalSince(s.created) * 1000 }
        s.lastChunk = now; s.lastActivity = now
        s.receipts.append(Receipt(hash: hash, start: start, frames: frames))
        s.snapshot.frames += frames; s.snapshot.chunks += 1
        s.snapshot.queueHighWaterFrames = max(s.snapshot.queueHighWaterFrames, queueFrames)
        try persist(s); try event(s, type: "chunk", queueFrames: queueFrames)
        do { try s.consumer?.append(chunk) } catch {
            fail(id: id, reason: "实时输出失败：\(error.localizedDescription)"); throw error
        }
        return ack(s)
    }
    public func stop(id: String, request: StopRequest) throws -> Acknowledgement {
        guard let s = sessions[id] else { throw ProtocolFailure(404, "会话不存在") }
        if let prior = s.stop {
            guard prior.finalSequence == request.finalSequence, prior.totalFrames == request.totalFrames else { throw ProtocolFailure(409, "停止参数冲突") }
            return ack(s)
        }
        guard s.snapshot.state == "receiving", request.finalSequence == s.receipts.count - 1,
              request.totalFrames == s.snapshot.frames else { throw ProtocolFailure(409, "停止未确认：缺片或总帧数不符") }
        do { try s.consumer?.finish() } catch { fail(id: id, reason: "结束实时输出失败：\(error.localizedDescription)"); throw error }
        try s.sink!.finish(); s.sink = nil
        let final = directory.appendingPathComponent("\(id).wav")
        try FileManager.default.moveItem(atPath: s.snapshot.file, toPath: final.path)
        s.snapshot.file = final.path; s.snapshot.state = "complete"; s.stop = request; activeID = nil
        try persist(s); try event(s, type: "complete"); return ack(s)
    }
    public func expire(now: Date = Date(), all: Bool = false) {
        for s in sessions.values where s.snapshot.state == "receiving" && (all || now.timeIntervalSince(s.lastActivity) > 10) {
            s.consumer?.cancel(); s.consumer = nil
            try? s.sink?.finish(); s.sink = nil; s.snapshot.state = "failed"
            s.snapshot.error = all ? "接收服务停止，会话未完成" : "超过10秒没有收到音频，会话未完成"
            if activeID == s.snapshot.sessionID { activeID = nil }; try? persist(s); try? event(s, type: "failed")
        }
    }
    public func fail(id: String, reason: String) {
        guard let s = sessions[id], s.snapshot.state == "receiving" else { return }
        s.consumer?.cancel(); s.consumer = nil
        try? s.sink?.finish(); s.sink = nil
        s.snapshot.state = "failed"; s.snapshot.error = reason
        if activeID == id { activeID = nil }; try? persist(s); try? event(s, type: "failed")
    }
    private func ack(_ s: Session) -> Acknowledgement { Acknowledgement(ack: s.receipts.count - 1, totalFrames: s.snapshot.frames, complete: s.snapshot.state == "complete") }
    private func event(_ s: Session, type: String, queueFrames: Int = 0) throws {
        let url = directory.appendingPathComponent("\(s.snapshot.sessionID).events.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
        let object: [String: Any] = ["event": type, "receiverTime": Date().timeIntervalSince1970,
            "frames": s.snapshot.frames, "chunks": s.snapshot.chunks, "queueFrames": queueFrames,
            "gapMS": s.snapshot.lastGapMS ?? 0]
        try handle.seekToEnd(); try handle.write(contentsOf: JSONSerialization.data(withJSONObject: object) + Data([10]))
    }
    private func persist(_ s: Session) throws {
        try JSONEncoder().encode(s.snapshot).write(to: directory.appendingPathComponent("\(s.snapshot.sessionID).json"), options: .atomic)
    }
}
