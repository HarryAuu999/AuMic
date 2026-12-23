import Foundation
import CryptoKit
import Synchronization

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
    public var transport: SessionStore.Transport?
}

/// Receiver sessions can move per-packet disk I/O to a serial worker. The WAV handle
/// is only touched there after creation. The mutex never encloses file I/O.
private final class WAVArchive: @unchecked Sendable {
    private struct State {
        var pendingFrames = 0
        var failure: String?
        var committed: SessionSnapshot?
        var finalized: SessionSnapshot?
    }
    private let state = Mutex(State())
    private var sink: WAVConsumer?
    private let queue: DispatchQueue?
    private let checkpointFrames: Int
    private var framesSinceCheckpoint = 0

    init(url: URL, queue: DispatchQueue?, checkpointFrames: Int,
         createCheckpoint: (@Sendable () throws -> Void)? = nil) throws {
        self.queue = queue
        self.checkpointFrames = checkpointFrames
        if let createCheckpoint, let queue {
            queue.async { [self] in
                do {
                    sink = try WAVConsumer(url: url)
                    try createCheckpoint()
                } catch { state.withLock { $0.failure = "无法创建录音归档：\(error.localizedDescription)" } }
            }
        } else {
            sink = try WAVConsumer(url: url)
        }
    }

    var failure: String? { state.withLock { $0.failure } }
    var committed: SessionSnapshot? { state.withLock { $0.committed } }
    var finalized: SessionSnapshot? { state.withLock { $0.finalized } }

    func append(_ chunk: PCMChunk, snapshot: SessionSnapshot, checkpoint: @escaping @Sendable () throws -> Void) throws {
        guard let queue else {
            try write(chunk, snapshot: snapshot, checkpoint: checkpoint)
            return
        }
        try state.withLock {
            if let error = $0.failure { throw ProtocolFailure(500, error) }
            guard chunk.frames <= CaptureLimits.queuedFrames - $0.pendingFrames else {
                throw ProtocolFailure(503, "录音写盘积压，请重新开始")
            }
            $0.pendingFrames += chunk.frames
        }
        queue.async { [self] in
            defer { state.withLock { $0.pendingFrames -= chunk.frames } }
            guard failure == nil else { return }
            do { try write(chunk, snapshot: snapshot, checkpoint: checkpoint) }
            catch { state.withLock { $0.failure = "录音写盘失败：\(error.localizedDescription)" } }
        }
    }

    private func write(_ chunk: PCMChunk, snapshot: SessionSnapshot, checkpoint: () throws -> Void) throws {
        guard let sink else { throw ProtocolFailure(500, "录音归档未打开") }
        try sink.append(chunk)
        state.withLock { $0.committed = snapshot }
        framesSinceCheckpoint += chunk.frames
        guard framesSinceCheckpoint >= checkpointFrames else { return }
        try sink.flush()
        try checkpoint()
        framesSinceCheckpoint = 0
    }

    func finish() throws {
        if let queue { try queue.sync { try sink?.finish() } }
        else { try sink?.finish() }
        if let failure { throw ProtocolFailure(500, failure) }
    }

    func finalize(_ commit: @escaping @Sendable (String?, SessionSnapshot?) -> SessionSnapshot) {
        queue?.async { [self] in
            var issue = failure
            do { try sink?.finish() }
            catch { if issue == nil { issue = error.localizedDescription } }
            let snapshot = commit(issue, committed)
            state.withLock { $0.finalized = snapshot }
        }
    }

    func waitForFinalization() { queue?.sync {} }
}

/// All methods belong to the server's serial queue (no UI/audio callback access).
public final class SessionStore {
    public enum Transport: String, Codable, Sendable { case wifi, bluetooth }
    public enum IncompleteAudio: Equatable {
        case discard, drain
    }
    public static let recentSessionLimit = 64
    private static let maximumWAVFrames = (Int(UInt32.max) - 36) / 2
    private struct Receipt { let hash: SHA256.Digest; let start: Int; let frames: Int }
    private final class Session {
        let key: String
        let transport: Transport
        let created = Date()
        var lastActivity = ContinuousClock.now
        var lastChunk: Date?
        var receipts: [Receipt] = []
        var snapshot: SessionSnapshot
        var sink: WAVArchive?
        var consumer: (any PCMConsumer)?
        var stop: StopRequest?
        var finalizingArchive = false
        init(id: String, key: String, transport: Transport, file: URL?) {
            self.key = key
            self.transport = transport
            snapshot = SessionSnapshot(sessionID: id, createdAt: Date(), state: "receiving", file: file?.path ?? "", transport: transport)
        }
    }
    public let directory: URL
    private var sessions: [String: Session] = [:]
    private var creationKeys: [String: String] = [:]
    private var creationOrder: [String] = []
    private var cancelledCreationKeys: [String] = []
    private var activeID: String?
    private let consumerFactory: ((String) throws -> any PCMConsumer)?
    private let archiveQueue: DispatchQueue?
    private let deferArchiveLifecycle: Bool
    public init(directory: URL, archiveQueue: DispatchQueue? = nil, deferArchiveLifecycle: Bool = false,
                consumerFactory: ((String) throws -> any PCMConsumer)? = nil) throws {
        self.directory = directory; self.consumerFactory = consumerFactory
        self.archiveQueue = archiveQueue
        self.deferArchiveLifecycle = deferArchiveLifecycle && archiveQueue != nil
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
    // An archive still being committed is busy, but no longer accepts audio.
    public var capturingID: String? {
        guard let activeID, sessions[activeID]?.finalizingArchive == false else { return nil }
        return activeID
    }
    public var isReceiving: Bool { activeID != nil }
    public func snapshot(createdWith key: String) -> SessionSnapshot? {
        creationKeys[key].flatMap { sessions[$0]?.snapshot }
    }
    public func create(key: String, spec: AudioSpec, transport: Transport = .wifi, saveRecording: Bool = true,
                       prepareConsumer: ((String) throws -> Void)? = nil) throws -> SessionCreated {
        guard spec == AudioSpec(), UUID(uuidString: key) != nil else { throw ProtocolFailure(400, "需要PCM16LE/16000Hz/mono及UUID幂等键") }
        guard !cancelledCreationKeys.contains(key) else { throw ProtocolFailure(409, "已在手表取消采集") }
        if let id = creationKeys[key] { return SessionCreated(sessionID: id) }
        guard activeID == nil else { throw ProtocolFailure(409, "已有录音会话，请先停止或等待超时") }
        let id = UUID().uuidString
        let file = saveRecording ? directory.appendingPathComponent("\(id).partial.wav") : nil
        let session = Session(id: id, key: key, transport: transport, file: file)
        do {
            try prepareConsumer?(id)
            session.consumer = try consumerFactory?(id)
            if let file {
                let snapshot = session.snapshot
                let recordCreation: @Sendable () throws -> Void = { [directory] in
                    try Self.persist(snapshot, in: directory)
                    try Self.event(snapshot, type: "created", queueFrames: 0, in: directory)
                }
                session.sink = try WAVArchive(url: file, queue: archiveQueue,
                                              checkpointFrames: transport == .bluetooth ? CaptureLimits.sampleRate / 4 : 1,
                                              createCheckpoint: deferArchiveLifecycle ? recordCreation : nil)
                if !deferArchiveLifecycle { try recordCreation() }
            }
        } catch {
            session.consumer?.cancel()
            try? session.sink?.finish()
            // Admission did not complete and no audio has been accepted for this ID.
            for name in ["\(id).partial.wav", "\(id).json", "\(id).events.jsonl"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
            throw error
        }
        sessions[id] = session; creationKeys[key] = id; activeID = id
        creationOrder.append(id)
        if creationOrder.count > Self.recentSessionLimit,
           let retired = sessions.removeValue(forKey: creationOrder.removeFirst()) {
            creationKeys.removeValue(forKey: retired.key)
        }
        return SessionCreated(sessionID: id)
    }
    public func appendBluetooth(id: String, chunk: PCMChunk) throws {
        guard let s = sessions[id], s.snapshot.state == "receiving", !s.finalizingArchive, s.transport == .bluetooth else {
            throw ProtocolFailure(409, "蓝牙会话未接收音频")
        }
        guard chunk.startFrame == s.snapshot.frames, chunk.frames > 0,
              chunk.data.count.isMultiple(of: 2), chunk.frames <= Self.maximumWAVFrames - s.snapshot.frames else {
            throw ProtocolFailure(409, "蓝牙帧不连续或超出上限")
        }
        try accept(chunk, in: s, queueFrames: 0)
        try deliver(chunk, to: s)
    }
    public func append(id: String, sequence: Int, start: Int, frames: Int, body: Data, queueFrames: Int = 0) throws -> Acknowledgement {
        guard let s = sessions[id] else { throw ProtocolFailure(404, "会话不存在") }
        guard s.snapshot.state == "receiving", !s.finalizingArchive, s.transport == .wifi else { throw ProtocolFailure(409, "Wi-Fi 会话未接收音频") }
        guard sequence >= 0, start >= 0, frames > 0, frames <= CaptureLimits.sampleRate, body.count == frames * 2,
              queueFrames >= 0, queueFrames <= CaptureLimits.queuedFrames else { throw ProtocolFailure(400, "音频帧数或长度无效") }
        let hash = SHA256.hash(data: body)
        if sequence < s.receipts.count {
            let r = s.receipts[sequence]
            guard r.hash == hash, r.start == start, r.frames == frames else { throw ProtocolFailure(409, "同序号音频内容冲突") }
            s.lastActivity = .now; return ack(s)
        }
        guard sequence == s.receipts.count, start == s.snapshot.frames else { throw ProtocolFailure(409, "音频缺片或起始帧不连续") }
        let end = s.snapshot.frames + frames
        guard end <= Self.maximumWAVFrames else { throw ProtocolFailure(413, "录音达到 WAV 文件大小上限") }
        let chunk = PCMChunk(sequence: sequence, startFrame: start, data: body)
        try accept(chunk, in: s, queueFrames: queueFrames)
        s.receipts.append(Receipt(hash: hash, start: start, frames: frames))
        try deliver(chunk, to: s)
        return ack(s)
    }
    private func accept(_ chunk: PCMChunk, in s: Session, queueFrames: Int) throws {
        var next = s.snapshot
        let now = Date()
        if let last = s.lastChunk {
            let gap = now.timeIntervalSince(last) * 1000
            next.lastGapMS = gap; next.maxGapMS = max(next.maxGapMS, gap)
        } else { next.firstChunkWaitMS = now.timeIntervalSince(s.created) * 1000 }
        next.frames += chunk.frames; next.chunks += 1
        next.queueHighWaterFrames = max(next.queueHighWaterFrames, queueFrames)
        let checkpoint = next
        try s.sink?.append(chunk, snapshot: checkpoint) { [directory] in
            try Self.persist(checkpoint, in: directory)
            try Self.event(checkpoint, type: "chunk", queueFrames: queueFrames, in: directory)
        }
        s.lastChunk = now; s.lastActivity = .now
        s.snapshot = next
    }
    private func deliver(_ chunk: PCMChunk, to s: Session) throws {
        do { try s.consumer?.append(chunk) }
        catch {
            fail(id: s.snapshot.sessionID, reason: "实时输出失败：\(error.localizedDescription)")
            throw error
        }
    }
    /// A Watch polling a previously accepted stop must not service another session's archive.
    public func stopReceipt(id: String, request: StopRequest) throws -> Acknowledgement? {
        guard let s = sessions[id], s.transport == .wifi, let prior = s.stop else { return nil }
        guard prior.finalSequence == request.finalSequence, prior.totalFrames == request.totalFrames else {
            throw ProtocolFailure(409, "停止参数冲突")
        }
        if s.snapshot.state == "failed" { throw ProtocolFailure(500, s.snapshot.error ?? "录音归档失败") }
        return ack(s)
    }
    public func stop(id: String, request: StopRequest, allowPendingArchive: Bool = false) throws -> Acknowledgement {
        checkArchive()
        guard let s = sessions[id], s.transport == .wifi else { throw ProtocolFailure(404, "Wi-Fi 会话不存在") }
        if try stopReceipt(id: id, request: request) == nil {
            guard s.snapshot.state == "receiving", !s.finalizingArchive, request.finalSequence == s.receipts.count - 1,
                  request.totalFrames == s.snapshot.frames else {
                throw ProtocolFailure(409, "停止未确认：缺片或总帧数不符")
            }
            try finish(s)
            s.stop = request
        }
        if s.finalizingArchive, !allowPendingArchive {
            s.sink?.waitForFinalization() // Preserve the immediate completion contract for older clients.
            checkArchive()
        }
        if s.snapshot.state == "failed" { throw ProtocolFailure(500, s.snapshot.error ?? "录音归档失败") }
        return ack(s)
    }
    public func stopBluetooth(id: String) throws {
        guard let s = sessions[id], s.snapshot.state == "receiving", !s.finalizingArchive, s.transport == .bluetooth, s.snapshot.frames > 0 else {
            throw ProtocolFailure(409, "蓝牙会话无法结束")
        }
        try finish(s)
    }
    private func finish(_ s: Session) throws {
        let id = s.snapshot.sessionID
        do {
            try s.consumer?.finish()
            if deferArchiveLifecycle, let sink = s.sink {
                finalizeArchive(s, sink: sink, failureReason: nil)
                return
            }
            if let sink = s.sink {
                try sink.finish()
                let final = directory.appendingPathComponent("\(id).wav")
                try FileManager.default.moveItem(atPath: s.snapshot.file, toPath: final.path)
                s.snapshot.file = final.path
            }
            var completed = s.snapshot
            completed.state = "complete"
            try Self.persist(completed, in: directory)
            try Self.event(completed, type: "complete", queueFrames: 0, in: directory)
            s.snapshot = completed
        } catch {
            fail(id: id, reason: error.localizedDescription)
            throw error
        }
        s.sink = nil
        activeID = nil
        s.consumer = nil
        s.receipts.removeAll()
    }
    public func expire(now: ContinuousClock.Instant = .now, all: Bool = false, beforeTimeout: (String) -> Void = { _ in }) {
        let timeout = CaptureLimits.receiverIdleSeconds
        guard let activeID, let session = sessions[activeID], !session.finalizingArchive,
              all || session.lastActivity.duration(to: now) > .seconds(timeout) else { return }
        if !all { beforeTimeout(activeID) }
        fail(id: activeID, reason: all ? "接收服务停止，会话未完成" : "超过\(timeout)秒没有收到音频，会话未完成",
             audio: all ? .discard : .drain)
    }
    public func checkArchive() {
        guard let activeID, let session = sessions[activeID], let sink = session.sink else { return }
        if let finalized = sink.finalized {
            session.snapshot = finalized
            session.sink = nil
            session.finalizingArchive = false
            self.activeID = nil
        } else if !session.finalizingArchive, let failure = sink.failure {
            fail(id: activeID, reason: failure, audio: .drain)
        }
    }
    public func interruptActive(reason: String) {
        if let activeID { fail(id: activeID, reason: reason, audio: .drain) }
    }
    public func abort(creationKey: String) throws {
        guard UUID(uuidString: creationKey) != nil else { throw ProtocolFailure(400, "取消请求需要录音的幂等键") }
        if let id = creationKeys[creationKey] {
            fail(id: id, reason: "已在手表取消采集", audio: .drain)
        } else if !cancelledCreationKeys.contains(creationKey) {
            // The abort can arrive before its create request on a different connection.
            cancelledCreationKeys.append(creationKey)
            if cancelledCreationKeys.count > Self.recentSessionLimit { cancelledCreationKeys.removeFirst() }
        }
    }
    public func fail(id: String, reason: String, audio: IncompleteAudio = .discard) {
        guard let s = sessions[id], s.snapshot.state == "receiving", !s.finalizingArchive else { return }
        if audio == .drain, s.snapshot.frames > 0 {
            do { try s.consumer?.finish() }
            catch { s.consumer?.cancel() }
        } else {
            s.consumer?.cancel()
        }
        s.consumer = nil
        if let sink = s.sink {
            if deferArchiveLifecycle {
                s.snapshot.state = "failed"
                s.snapshot.error = reason
                finalizeArchive(s, sink: sink, failureReason: reason)
                return
            }
            do { try sink.finish() }
            catch {
                if let committed = sink.committed { s.snapshot = committed }
                else { s.snapshot.frames = 0; s.snapshot.chunks = 0 }
            }
            s.sink = nil
        }
        s.receipts.removeAll()
        s.snapshot.state = "failed"; s.snapshot.error = reason
        if activeID == id { activeID = nil }; try? persist(s); try? event(s, type: "failed")
    }

    private func finalizeArchive(_ session: Session, sink: WAVArchive, failureReason: String?) {
        session.finalizingArchive = true
        session.consumer = nil
        session.receipts.removeAll()
        let initial = session.snapshot
        sink.finalize { [directory] archiveError, committed in
            var result = initial
            var reason = failureReason ?? archiveError
            if archiveError != nil {
                result.frames = committed?.frames ?? 0
                result.chunks = committed?.chunks ?? 0
                if !FileManager.default.fileExists(atPath: result.file) { result.file = "" }
            }
            do {
                if reason == nil {
                    let final = directory.appendingPathComponent("\(initial.sessionID).wav")
                    try FileManager.default.moveItem(atPath: initial.file, toPath: final.path)
                    result.file = final.path
                }
                result.state = reason == nil ? "complete" : "failed"
                result.error = reason
                try Self.event(result, type: result.state, queueFrames: 0, in: directory)
                try Self.persist(result, in: directory)
            } catch {
                if reason == nil { reason = "录音归档提交失败：\(error.localizedDescription)" }
                result.state = "failed"
                result.error = reason
                try? Self.persist(result, in: directory)
            }
            return result
        }
    }
    private func ack(_ s: Session) -> Acknowledgement { Acknowledgement(ack: s.snapshot.chunks - 1, totalFrames: s.snapshot.frames, complete: s.snapshot.state == "complete") }
    private func event(_ s: Session, type: String) throws { try Self.event(s.snapshot, type: type, queueFrames: 0, in: directory) }
    private static func event(_ snapshot: SessionSnapshot, type: String, queueFrames: Int, in directory: URL) throws {
        guard !snapshot.file.isEmpty else { return }
        let url = directory.appendingPathComponent("\(snapshot.sessionID).events.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
        let object: [String: Any] = ["event": type, "receiverTime": Date().timeIntervalSince1970,
            "frames": snapshot.frames, "chunks": snapshot.chunks, "queueFrames": queueFrames,
            "gapMS": snapshot.lastGapMS ?? 0]
        try handle.seekToEnd(); try handle.write(contentsOf: JSONSerialization.data(withJSONObject: object) + Data([10]))
    }
    private func persist(_ s: Session) throws { try Self.persist(s.snapshot, in: directory) }
    private static func persist(_ snapshot: SessionSnapshot, in directory: URL) throws {
        guard !snapshot.file.isEmpty else { return }
        try JSONEncoder().encode(snapshot).write(to: directory.appendingPathComponent("\(snapshot.sessionID).json"), options: .atomic)
    }
}
