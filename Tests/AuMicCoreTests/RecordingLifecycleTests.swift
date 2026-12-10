import Foundation
import Testing
@testable import AuMicCore

@MainActor private final class SuspendedCapture {
    var lifecycle = RecordingLifecycle()
    func resumeAfterConversion(run: UUID, gate: AsyncStream<Void>) async {
        for await _ in gate { break }
        // Same gate used by the production model when a converter/network await returns.
        if lifecycle.isCurrent(run) { lifecycle.move(to: .finishing, run: run) }
    }
}
struct RecordingLifecycleTests {
    @Test func systemInterruptionOnlyAffectsActiveInput() throws {
        var lifecycle = RecordingLifecycle()
        #expect(!lifecycle.canInterruptInput)
        let started = lifecycle.begin()
        let run = try #require(started)
        #expect(lifecycle.canInterruptInput)
        #expect(lifecycle.move(to: .recording, run: run) == true)
        #expect(lifecycle.canInterruptInput)
        #expect(lifecycle.move(to: .finishing, run: run) == true)
        #expect(!lifecycle.canInterruptInput)
        lifecycle.fail()
        #expect(!lifecycle.canInterruptInput)
    }

    @Test @MainActor func failureDuringConversionCannotLeaveFinishing() async throws {
        let capture = SuspendedCapture()
        let started = capture.lifecycle.begin(); let id = try #require(started)
        #expect(capture.lifecycle.move(to: .recording, run: id) == true)
        let (gate, continuation) = AsyncStream<Void>.makeStream()
        let worker = Task { await capture.resumeAfterConversion(run: id, gate: gate) }
        await Task.yield()
        capture.lifecycle.fail()
        continuation.yield(()); continuation.finish(); await worker.value
        #expect(capture.lifecycle.phase == .failed)
        #expect(capture.lifecycle.begin() != nil) // controls can start a new run
    }
    @Test func cancelledFinishingCannotOverwriteNewRun() throws {
        var state = RecordingLifecycle()
        let started = state.begin(); let old = try #require(started)
        #expect(state.begin() == nil) // rapid repeated start never creates a second capture
        #expect(state.move(to: .recording, run: old) == true); #expect(state.move(to: .finishing, run: old) == true)
        state.cancel()
        let restarted = state.begin(); let new = try #require(restarted)
        #expect(state.move(to: .recording, run: new) == true)
        #expect(state.move(to: .idle, run: old) == false); #expect(state.move(to: .finishing, run: old) == false)
        #expect(state.phase == .recording); #expect(state.isCurrent(new))
    }
    @Test(arguments: [RecordingLifecycle.Transport.bluetooth, .wifi])
    func unfinishedTransportCleanupDoesNotBlockTheOtherTransport(_ failedRoute: RecordingLifecycle.Transport) throws {
        let otherRoute: RecordingLifecycle.Transport = failedRoute == .bluetooth ? .wifi : .bluetooth
        var state = RecordingLifecycle()
        let started = state.begin(transport: failedRoute)
        let old = try #require(started)
        let recording = state.move(to: .recording, run: old)
        let finishing = state.move(to: .finishing, run: old)
        #expect(recording && finishing)
        state.fail()
        state.beginCleanup(failedRoute)

        let attemptedRetry = state.begin(transport: failedRoute)
        #expect(attemptedRetry == nil)
        let alternate = state.begin(transport: otherRoute)
        let next = try #require(alternate)
        state.endCleanup(failedRoute)
        #expect(state.isCurrent(next) && state.phase == .connecting)
        state.cancel()
        let retry = state.begin(transport: failedRoute)
        #expect(retry != nil)
    }
    @Test(arguments: [false, true]) func interruptedActivationKeepsTheNextRunOutUntilCleanup(failed: Bool) throws {
        var state = RecordingLifecycle()
        let first = state.begin()
        let old = try #require(first)
        let began = state.beginAudioActivation(run: old)
        #expect(began)
        if failed { state.fail() }
        else { state.cancel() }
        let triedTooSoon = state.begin()
        #expect(triedTooSoon == nil)
        let shouldDeactivate = state.endAudioActivation(run: old)
        #expect(shouldDeactivate)
        let restart = state.begin()
        let new = try #require(restart)
        let newActivation = state.beginAudioActivation(run: new)
        #expect(newActivation)
        let staleCompletion = state.endAudioActivation(run: old)
        #expect(!staleCompletion && state.isActivatingAudio)
        let currentCompletion = state.endAudioActivation(run: new)
        #expect(!currentCompletion && !state.isActivatingAudio)
        let recording = state.move(to: .recording, run: new)
        #expect(recording)
    }
    @Test func completedLocalCheckReturnsIdleAndAllowsRepeat() throws {
        var state = RecordingLifecycle()
        for _ in 0..<3 {
            let started = state.begin(); let id = try #require(started)
            #expect(state.move(to: .recording, run: id) == true)
            #expect(state.move(to: .finishing, run: id) == true)
            #expect(state.move(to: .idle, run: id) == true)
            #expect(state.phase == .idle); #expect(!state.isCurrent(id))
        }
    }
    @Test func unchangedStartupNotificationDoesNotRejectAudio() {
        #expect(!CaptureConfiguration.requiresRestart(isRunning: true, expectedRate: 48000, expectedChannels: 1, actualRate: 48000, actualChannels: 1))
        #expect(CaptureConfiguration.requiresRestart(isRunning: false, expectedRate: 48000, expectedChannels: 1, actualRate: 48000, actualChannels: 1))
        #expect(CaptureConfiguration.requiresRestart(isRunning: true, expectedRate: 48000, expectedChannels: 1, actualRate: 44100, actualChannels: 1))
        #expect(CaptureConfiguration.requiresRestart(isRunning: true, expectedRate: 48000, expectedChannels: 1, actualRate: 48000, actualChannels: 2))
    }
}
