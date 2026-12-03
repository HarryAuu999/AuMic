import Foundation
import Synchronization
import Testing
@testable import AuMicCore

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct State: Sendable {
        var attempts = 0; var paths: [String] = []; var conflict = false; var failAll = false
        var slow = false; var pendingStops = 0; var stops = 0
        var healthTimeouts = 0; var healthAttempts = 0
        var unreachableName = false; var wrongReceiver = false
        var stallPrimaryUpload = false
        var addresses: [String] = []; var authHeaders: [String?] = []
        var creationKeys: [String?] = []
    }
    static let state = Mutex(State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let state = Self.state.withLock { state in
            state.paths.append(path)
            state.addresses.append(request.url!.host!)
            state.authHeaders.append(request.value(forHTTPHeaderField: "Authorization"))
            if path == "/v1/sessions" || path == "/v1/sessions/abort" {
                state.creationKeys.append(request.value(forHTTPHeaderField: "Idempotency-Key"))
            }
            if path == "/health" { state.healthAttempts += 1 }
            if path.contains("chunks") { state.attempts += 1 }
            if path.hasSuffix("/stop") { state.stops += 1 }
            return state
        }
        if state.slow { Thread.sleep(forTimeInterval: 0.2) }
        let body: String
        let status: Int
        if path == "/health",
           state.healthAttempts <= state.healthTimeouts || (state.unreachableName && request.url!.host == "localhost") {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return
        }
        if path.contains("chunks"), (state.attempts == 1 || state.failAll || (state.stallPrimaryUpload && request.url!.host == "localhost")), !state.conflict {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return
        }
        if path == "/health" {
            status = 200
            let challenge = request.value(forHTTPHeaderField: Health.addressChallengeHeader).flatMap(UUID.init(uuidString:))
            let proof = challenge.map { Health.proveAddress($0, token: state.wrongReceiver ? "another-mac" : "test-only") }
            body = String(decoding: try! JSONEncoder().encode(Health(available: true, addressProof: proof)), as: UTF8.self)
        }
        else if path == "/v1/sessions" { status = 200; body = "{\"sessionID\":\"session\"}" }
        else if path.contains("chunks") {
            status = state.conflict ? 409 : 200
            body = state.conflict ? "{\"error\":\"冲突\"}" : "{\"ack\":0,\"totalFrames\":8000,\"complete\":false}"
        } else {
            status = 200
            let complete = state.stops > state.pendingStops
            body = "{\"ack\":0,\"totalFrames\":8000,\"complete\":\(complete)}"
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@Suite(.serialized) struct TransportTests {
    private func client(fallback: URL? = nil) -> WatchTransport {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [StubProtocol.self]
        return WatchTransport(base: URL(string: "http://localhost")!, token: "test-only", fallback: fallback,
                              configuration: config, progress: { _ in })
    }
    private let chunk = PCMChunk(sequence: 0, startFrame: 0, data: Data(repeating: 1, count: 16000))
    @Test func explicitAbortUsesTheCreateKeyAndIsSubmittedOnlyOnce() async throws {
        StubProtocol.state.withLock { $0 = .init() }
        let c = client()
        try await c.create()
        await c.abort()
        await c.abort()
        let state = StubProtocol.state.withLock { $0 }
        #expect(state.paths == ["/v1/sessions", "/v1/sessions/abort"])
        let key = try #require(state.creationKeys.first ?? nil)
        #expect(state.creationKeys.last == .some(key))
        await #expect(throws: CancellationError.self) { try await c.enqueue(chunk) }
    }
    @Test func transientHealthTimeoutDoesNotPreventCapture() async throws {
        StubProtocol.state.withLock { $0 = .init(healthTimeouts: 1) }
        let c = client()
        _ = try await c.health()
        try await c.create()
        #expect(StubProtocol.state.withLock { $0.paths } == ["/health", "/health", "/v1/sessions"])
        await c.cancel()
    }
    @Test func nameTimeoutUsesVerifiedAddressForTheWholeRecording() async throws {
        StubProtocol.state.withLock { $0 = .init(unreachableName: true) }
        let c = client(fallback: URL(string: "http://192.168.0.2")!)
        _ = try await c.health()
        try await c.create()
        try await c.enqueue(chunk)
        try await c.finish(finalSequence: 0, totalFrames: 8000)
        let state = StubProtocol.state.withLock { $0 }
        #expect(state.addresses == ["localhost", "192.168.0.2", "192.168.0.2", "192.168.0.2", "192.168.0.2", "192.168.0.2"])
        #expect(state.paths.filter { $0 == "/v1/sessions" }.count == 1)
        #expect(state.authHeaders.prefix(2).allSatisfy { $0 == nil })
    }
    @Test func reassignedFallbackAddressDoesNotReceiveCredentialsOrRecording() async {
        StubProtocol.state.withLock { $0 = .init(unreachableName: true, wrongReceiver: true) }
        let c = client(fallback: URL(string: "http://192.168.0.2")!)
        await #expect(throws: ProtocolFailure.self) { try await c.health() }
        let state = StubProtocol.state.withLock { $0 }
        #expect(state.paths == Array(repeating: "/health", count: 4))
        #expect(state.authHeaders.allSatisfy { $0 == nil })
        await c.cancel()
    }
    @Test func lostResponseRetriesBeforeStop() async throws {
        StubProtocol.state.withLock { $0 = .init() }
        let c = client(); _ = try await c.health(); try await c.create(); try await c.enqueue(chunk)
        try await c.finish(finalSequence: 0, totalFrames: 8000)
        let state = StubProtocol.state.withLock { $0 }
        #expect(state.attempts == 2); #expect(state.paths.last == "/v1/sessions/session/stop")
    }
    @Test func firstUploadStallRecoversOnVerifiedAddressWithoutOpeningAnotherRecording() async throws {
        StubProtocol.state.withLock { $0 = .init(stallPrimaryUpload: true) }
        let c = client(fallback: URL(string: "http://192.168.0.2")!)
        _ = try await c.health()
        try await c.create()
        try await c.enqueue(chunk)
        try await c.finish(finalSequence: 0, totalFrames: 8000)
        let state = StubProtocol.state.withLock { $0 }
        #expect(state.paths == ["/health", "/v1/sessions", "/v1/sessions/session/chunks/0", "/health",
                                "/v1/sessions/session/chunks/0", "/v1/sessions/session/stop"])
        #expect(state.addresses.suffix(3).allSatisfy { $0 == "192.168.0.2" })
        #expect(state.authHeaders[3] == nil)
    }

    @Test func wrongReceiverNeverGetsAudioDuringUploadRecovery() async throws {
        StubProtocol.state.withLock { $0 = .init(wrongReceiver: true, stallPrimaryUpload: true) }
        let c = client(fallback: URL(string: "http://192.168.0.2")!)
        try await c.create()
        try await c.enqueue(chunk)
        await #expect(throws: URLError.self) { try await c.finish(finalSequence: 0, totalFrames: 8000) }
        let state = StubProtocol.state.withLock { $0 }
        let alternate = state.addresses.indices.filter { state.addresses[$0] == "192.168.0.2" }
        #expect(alternate.count == 1)
        #expect(alternate.allSatisfy { state.paths[$0] == "/health" && state.authHeaders[$0] == nil })
    }

    @Test func waitsForPlaybackAfterUpload() async throws {
        StubProtocol.state.withLock { $0 = .init(pendingStops: 2) }
        let c = client()
        try await c.create()
        try await c.enqueue(chunk)
        try await c.finish(finalSequence: 0, totalFrames: 8000)
        #expect(StubProtocol.state.withLock { $0.stops } == 3)
    }

    @Test func expiredStopDeadlineDoesNotSendStop() async throws {
        StubProtocol.state.withLock { $0 = .init() }
        let c = client()
        try await c.create()
        let deadline = ContinuousClock.now.advanced(by: .seconds(-1))
        await #expect(throws: ProtocolFailure.self) {
            try await c.finish(finalSequence: -1, totalFrames: 0, deadline: deadline)
        }
        #expect(StubProtocol.state.withLock { $0.stops } == 0)
        await c.cancel()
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
