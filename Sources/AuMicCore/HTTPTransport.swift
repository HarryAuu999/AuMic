import Foundation

private final class ReceiverSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct UploadProgress: Sendable {
    public let frames: Int
    public let ack: Int
    public let queuedFrames: Int
    public let highWater: Int
    public let rttMS: Double
}
public actor WatchTransport {
    private var base: URL
    private let fallback: URL?
    private let token: String
    private let session: URLSession
    private var sessionID: String?
    private var pending: [PCMChunk] = []
    private var budget = QueueBudget()
    private var pump: Task<Void, Never>?
    private var failure: (any Error)?
    private var acknowledged = -1
    private var acknowledgedFrames = 0
    private let progress: @Sendable (UploadProgress) -> Void
    public init(base: URL, token: String, fallback: URL? = nil, configuration: URLSessionConfiguration? = nil,
                progress: @escaping @Sendable (UploadProgress) -> Void) {
        self.base = base; self.fallback = fallback; self.token = token; self.progress = progress
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2; config.timeoutIntervalForResource = 3
        config.waitsForConnectivity = false; config.httpMaximumConnectionsPerHost = 1
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: ReceiverSessionDelegate(), delegateQueue: nil)
    }
    public func health() async throws -> Double {
        let started = Date()
        for attempt in 0..<2 {
            do {
                try await validateHealth(at: base)
                try check()
                return Date().timeIntervalSince(started) * 1000
            } catch let error as URLError where Self.isReachabilityError(error) {
                try check()
                try Task.checkCancellation()
                if sessionID == nil, let fallback, fallback != base, await recognizesFallback(fallback) {
                    try check()
                    try Task.checkCancellation()
                    base = fallback
                    return Date().timeIntervalSince(started) * 1000
                }
                try check()
                try Task.checkCancellation()
                guard attempt == 0 else { break }
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        throw ProtocolFailure(503, "Wi-Fi 连不上 Mac，请确认手表能访问 Mac 的局域网")
    }
    private func validateHealth(at address: URL, challenge: UUID? = nil) async throws {
        let headers = challenge.map { [Health.addressChallengeHeader: $0.uuidString] } ?? [:]
        let data = try await request(path: "health", method: "GET", data: nil, headers: headers, retry: false,
                                     at: address, authorized: false)
        let health = try JSONDecoder().decode(Health.self, from: data)
        guard health.protocolVersion == 1, health.available else { throw ProtocolFailure(503, "接收端协议不匹配或未就绪") }
        if let challenge, !health.confirmsAddress(challenge, token: token) {
            throw ProtocolFailure(403, "备用地址不是已配置的 AuMic 接收端")
        }
    }
    private func recognizesFallback(_ address: URL) async -> Bool {
        do {
            try await validateHealth(at: address, challenge: UUID())
            return true
        } catch { return false }
    }
    private static func isReachabilityError(_ error: URLError) -> Bool {
        [.timedOut, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet]
            .contains(error.code)
    }
    public func create() async throws {
        let key = UUID().uuidString
        let data = try await request(path: "v1/sessions", data: JSONEncoder().encode(AudioSpec()), headers: ["Idempotency-Key": key])
        sessionID = try JSONDecoder().decode(SessionCreated.self, from: data).sessionID
    }
    public func enqueue(_ chunk: PCMChunk) throws {
        if let failure { throw failure }
        try budget.reserve(chunk.frames)
        pending.append(chunk)
        if pump == nil { pump = Task { await self.sendPending() } }
    }
    private func sendPending() async {
        while !pending.isEmpty, failure == nil, !Task.isCancelled {
            let chunk = pending[0]
            do {
                guard let sessionID else { throw ProtocolFailure(400, "会话尚未创建") }
                let start = Date()
                let response = try await request(path: "v1/sessions/\(sessionID)/chunks/\(chunk.sequence)", data: chunk.data, headers: [
                    "Content-Type": "application/octet-stream", "X-Start-Frame": "\(chunk.startFrame)",
                    "X-Frame-Count": "\(chunk.frames)", "X-Queue-Frames": "\(budget.frames)"
                ])
                try Task.checkCancellation()
                if let failure { throw failure }
                let ack = try JSONDecoder().decode(Acknowledgement.self, from: response)
                guard ack.ack == chunk.sequence, ack.totalFrames == chunk.startFrame + chunk.frames, !ack.complete else { throw ProtocolFailure(409, "接收端确认帧数不符") }
                acknowledged = ack.ack; acknowledgedFrames = ack.totalFrames
                pending.removeFirst(); budget.release(chunk.frames)
                progress(UploadProgress(frames: acknowledgedFrames, ack: acknowledged, queuedFrames: budget.frames, highWater: budget.highWater, rttMS: Date().timeIntervalSince(start) * 1000))
            } catch { failure = error }
        }
        pump = nil
    }
    public func check() throws { if let failure { throw failure } }
    public func finish(finalSequence: Int, totalFrames: Int) async throws {
        while let pump { await pump.value }
        if let failure { throw failure }
        guard let sessionID, acknowledged == finalSequence, acknowledgedFrames == totalFrames else { throw ProtocolFailure(409, "音频尚未全部确认") }
        let path = "v1/sessions/\(sessionID)/stop"
        let body = try JSONEncoder().encode(StopRequest(finalSequence: finalSequence, totalFrames: totalFrames))
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while true {
            try check()
            let data = try await request(path: path, data: body, headers: ["X-Wait-For-Playback": "1"])
            let ack = try JSONDecoder().decode(Acknowledgement.self, from: data)
            guard ack.ack == finalSequence, ack.totalFrames == totalFrames else {
                throw ProtocolFailure(409, "停止确认的音频帧数不符")
            }
            if ack.complete { break }
            guard .now < deadline else { throw ProtocolFailure(504, "Mac 尚未播完尾音") }
            try await Task.sleep(for: .milliseconds(200))
        }
        session.finishTasksAndInvalidate()
    }
    public func cancel() { failure = CancellationError(); pump?.cancel(); pending.removeAll(); session.invalidateAndCancel() }
    private func request(path: String, method: String = "POST", data: Data?, headers: [String: String] = [:],
                         retry: Bool = true, at address: URL? = nil, authorized: Bool = true) async throws -> Data {
        var request = URLRequest(url: (address ?? base).appendingPathComponent(path))
        request.httpMethod = method; request.httpBody = data
        if authorized { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        // A single serial request, <= 2 attempts, <= ~6s. Queue includes the in-flight chunk.
        for attempt in 0..<(retry ? 2 : 1) {
            try Task.checkCancellation()
            do {
                let (body, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw ProtocolFailure(502, "没有HTTP响应") }
                guard http.statusCode == 200 else {
                    let message = (try? JSONSerialization.jsonObject(with: body) as? [String: String])?["error"] ?? "接收端拒绝请求"
                    throw ProtocolFailure(http.statusCode, "HTTP \(http.statusCode)：\(message)")
                }
                return body
            } catch {
                if error is ProtocolFailure || attempt == (retry ? 1 : 0) || Task.isCancelled { throw error }
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        throw ProtocolFailure(503, "上传失败")
    }
}
