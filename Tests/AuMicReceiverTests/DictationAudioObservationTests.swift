import Foundation
import Synchronization

import Testing
@testable import AuMicReceiver

@Test func tracksOnlyANewReaderOnTheWatchInput() {
    let background = DictationAudioClient(object: 10, pid: 100)
    let dictation = DictationAudioClient(object: 11, pid: 101)
    let baseline = DictationAudioSnapshot(readers: [background], watchReaders: [])
    let wrongRoute = DictationAudioSnapshot(readers: [background, dictation], watchReaders: [])
    let divertedBackground = DictationAudioSnapshot(readers: [background], watchReaders: [background])
    let onWatchInput = DictationAudioSnapshot(readers: [background, dictation], watchReaders: [dictation])

    #expect(wrongRoute.startedReader(since: baseline) == nil)
    #expect(divertedBackground.startedReader(since: baseline) == nil)
    #expect(onWatchInput.startedReader(since: baseline) == dictation)
    #expect(!onWatchInput.hasStopped(dictation))
    #expect(!wrongRoute.hasStopped(dictation))
    #expect(!divertedBackground.hasStopped(dictation))
    #expect(baseline.hasStopped(dictation))
}

@Test func observationFailurePreservesItsCause() async {
    let endpoint = DictationEndpoint(trusted: { true }, activate: {}, start: { _ in 1 }, stop: { _, _ in },
                                    observe: { throw ObservationProbeFailure() })
    do {
        _ = try await endpoint.waitForReader(since: .init(readers: [], watchReaders: []))
        Issue.record("Query failure was accepted")
    } catch {
        #expect(error.localizedDescription.contains("probe observation unavailable"))
    }
}

private struct ObservationProbeFailure: Error, LocalizedError {
    var errorDescription: String? { "probe observation unavailable" }
}

@Test @MainActor func retryStartsOnlyAfterObservedIdle() async throws {
    let posts = Mutex(0)
    let client = DictationAudioClient(object: 1, pid: 2)
    let endpoint = DictationEndpoint(trusted: { true }, activate: {}, start: { _ in 2 }, stop: { _, _ in }, observe: {
        let active = posts.withLock { $0 >= 2 }
        return .init(readers: active ? [client] : [], watchReaders: active ? [client] : [])
    })
    let (_, result) = try await endpoint.startConfirmed(since: .init(readers: [], watchReaders: [])) {
        posts.withLock { $0 += 1 }
        return 2
    }
    #expect(result == client)
    #expect(posts.withLock { $0 } == 2)
}

@Test @MainActor func failedQueryNeverPostsRetry() async {
    let posts = Mutex(0)
    let endpoint = DictationEndpoint(trusted: { true }, activate: {}, start: { _ in 2 }, stop: { _, _ in },
                                    observe: { throw ObservationProbeFailure() })
    do {
        _ = try await endpoint.startConfirmed(since: .init(readers: [], watchReaders: [])) {
            posts.withLock { $0 += 1 }
            return 2
        }
        Issue.record("Unavailable observation accepted")
    } catch {
        #expect(posts.withLock { $0 } == 1)
    }
}

@Test func uncertainDictationHasItsOwnTitle() {
    var snapshot = ReceiverSnapshot()
    snapshot.pending = true
    snapshot.needsRecovery = true
    snapshot.linkState = .uncertain
    #expect(snapshot.recoveryTitle == "无法确认 Codex 听写状态")
    snapshot.linkState = .armed
    #expect(snapshot.recoveryTitle == "麦克风切换未完成")
}

@Test @MainActor func delayedStartDoesNotReceiveSecondToggle() async throws {
    let posts = Mutex(0)
    let began = ContinuousClock.now
    let client = DictationAudioClient(object: 1, pid: 2)
    let endpoint = DictationEndpoint(trusted: { true }, activate: {}, start: { _ in 2 }, stop: { _, _ in }, observe: {
        let active = began.duration(to: .now) >= .seconds(1)
        return .init(readers: active ? [client] : [], watchReaders: active ? [client] : [])
    })
    _ = try await endpoint.startConfirmed(since: .init(readers: [], watchReaders: [])) {
        posts.withLock { $0 += 1 }
        return 2
    }
    #expect(posts.withLock { $0 } == 1)
}

@Test @MainActor func cancellationPreventsRetry() async throws {
    let posts = Mutex(0)
    let endpoint = DictationEndpoint(trusted: { true }, activate: {}, start: { _ in 2 }, stop: { _, _ in },
                                    observe: { .init(readers: [], watchReaders: []) })
    let task = Task { @MainActor in
        try await endpoint.startConfirmed(since: .init(readers: [], watchReaders: [])) {
            posts.withLock { $0 += 1 }
            return 2
        }
    }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    do { _ = try await task.value; Issue.record("Cancelled start completed") }
    catch { #expect(error is CancellationError) }
    #expect(posts.withLock { $0 } == 1)
}

@Test func draftRequiresConfirmedIdleEvenOutsideAutomaticDictation() {
    let client = DictationAudioClient(object: 1, pid: 2)
    func endpoint(_ snapshot: DictationAudioSnapshot?) -> DictationEndpoint {
        DictationEndpoint(trusted: { true }, activate: {}, start: { _ in 1 }, stop: { _, _ in }, observe: {
            guard let snapshot else { throw ObservationProbeFailure() }
            return snapshot
        })
    }
    let deadline = Date.now.addingTimeInterval(5)
    let idle = endpoint(.init(readers: [], watchReaders: []))
    #expect(idle.canSendDraft(until: deadline))
    #expect(!idle.canSendDraft(until: .distantPast))
    #expect(!endpoint(nil).canSendDraft(until: deadline))
    #expect(!endpoint(.init(readers: [client], watchReaders: [])).canSendDraft(until: deadline))
}

@Test func onlyDeviceLessCodexSpectrumIsIgnored() throws {
    let helper = "/Applications/ChatGPT.app/Contents/Resources/native/system-audio-spectrum"
    func count(_ path: String?, _ devices: [UInt32] = [], _ target: String = "com.openai.codex") throws -> Bool {
        try DictationAudioSnapshot.countAsReader(inputs: devices, target: target, executable: path,
                                                  bundleID: { $0.lastPathComponent == "ChatGPT.app" ? "com.openai.codex" : nil })
    }
    #expect(throws: (any Error).self) { try count(helper.replacingOccurrences(of: "ChatGPT.app", with: "Other.app")) }
    #expect(try !count(helper))
    #expect(try count(helper, [42]))
    #expect(try count(nil, [42]))
    #expect(throws: (any Error).self) { try count(nil) }
    #expect(throws: (any Error).self) { try count(helper + "-other") }
    #expect(throws: (any Error).self) { try count("/tmp/system-audio-spectrum") }
    #expect(throws: (any Error).self) { try count(helper, [], "another.target") }
    #expect(throws: (any Error).self) { try count("/Applications/ChatGPT.app/Contents/MacOS/ChatGPT") }
}
