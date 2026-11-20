import Foundation
import Synchronization
import Testing
@testable import AuMicCore

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct State: Sendable { var attempts = 0; var paths: [String] = []; var conflict = false; var failAll = false; var slow = false }
    static let state = Mutex(State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let state = Self.state.withLock { state in
            state.paths.append(path)
            if path.contains("chunks") { state.attempts += 1 }
            return state
        }
        if state.slow { Thread.sleep(forTimeInterval: 0.2) }
        let body: String
        let status: Int
        if path.contains("chunks"), (state.attempts == 1 || state.failAll), !state.conflict {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return
        }
        if path == "/health" { status = 200; body = "{\"protocolVersion\":1,\"available\":true}" }
        else if path == "/v1/sessions" { status = 200; body = "{\"sessionID\":\"session\"}" }
        else if path.contains("chunks") {
            status = state.conflict ? 409 : 200
            body = state.conflict ? "{\"error\":\"冲突\"}" : "{\"ack\":0,\"totalFrames\":8000,\"complete\":false}"
        } else { status = 200; body = "{\"ack\":0,\"totalFrames\":8000,\"complete\":true}" }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@Suite(.serialized) struct TransportTests {
    private func client() -> WatchTransport {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [StubProtocol.self]
        return WatchTransport(base: URL(string: "http://localhost")!, token: "test-only", configuration: config, progress: { _ in })
    }
    private let chunk = PCMChunk(sequence: 0, startFrame: 0, data: Data(repeating: 1, count: 16000))
    @Test func lostResponseRetriesBeforeStop() async throws {
        StubProtocol.state.withLock { $0 = .init() }
        let c = client(); _ = try await c.health(); try await c.create(); try await c.enqueue(chunk)
        try await c.finish(finalSequence: 0, totalFrames: 8000)
        let state = StubProtocol.state.withLock { $0 }
        #expect(state.attempts == 2); #expect(state.paths.last == "/v1/sessions/session/stop")
    }
    @Test func conflictsAreNotRetriedOrCompleted() async throws {
        StubProtocol.state.withLock { $0 = .init(conflict: true) }
        let c = client(); try await c.create(); try await c.enqueue(chunk)
        await #expect(throws: ProtocolFailure.self) { try await c.finish(finalSequence: 0, totalFrames: 8000) }
        let state = StubProtocol.state.withLock { $0 }
        #expect(state.attempts == 1); #expect(!state.paths.contains { $0.hasSuffix("stop") })
        await c.cancel()
    }
    @Test func repeatedNetworkFailureStopsAfterTwoAttempts() async throws {
        StubProtocol.state.withLock { $0 = .init(failAll: true) }
        let c = client(); try await c.create(); try await c.enqueue(chunk)
        await #expect(throws: (any Error).self) { try await c.finish(finalSequence: 0, totalFrames: 8000) }
        #expect(StubProtocol.state.withLock { $0.attempts } == 2)
        await c.cancel()
    }
    @Test func cancellationDuringRequestDoesNotComplete() async throws {
        StubProtocol.state.withLock { $0 = .init(slow: true) }
        let c = client(); try await c.create(); try await c.enqueue(chunk)
        try await Task.sleep(for: .milliseconds(30)); await c.cancel()
        await #expect(throws: (any Error).self) { try await c.finish(finalSequence: 0, totalFrames: 8000) }
        #expect(!StubProtocol.state.withLock { $0.paths }.contains { $0.hasSuffix("stop") })
    }
}
