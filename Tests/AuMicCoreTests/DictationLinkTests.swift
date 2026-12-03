import Foundation
import Testing
@testable import AuMicCore

struct DictationLinkTests {
    @Test func shortRecordingWaitsForStartResultAndDoesNotRepeatStop() throws {
        let link = DictationLink(toggle: {})
        try link.arm()
        #expect(try link.requestStart(id: "short"))
        #expect(try !link.requestStart(id: "short"))
        link.uploaded(id: "short")
        #expect(!link.requestStop(id: "short"))
        link.didStart(id: "old")
        #expect(link.state == .starting)
        link.didStart(id: "short")
        #expect(link.state == .draining)
        #expect(link.requestStop(id: "short"))
        #expect(!link.requestStop(id: "short"))
        #expect(link.state == .stopping)
        link.didStop(id: "short")
        #expect(link.state == .ended)
    }

    @Test func lateStartResultAfterCancelCannotReopenRecording() throws {
        let link = DictationLink(toggle: {})
        try link.arm()
        #expect(try link.requestStart(id: "cancelled"))
        link.failed(id: "cancelled")
        link.didStart(id: "cancelled")
        link.uploaded(id: "cancelled")
        #expect(!link.requestStop(id: "cancelled"))
        #expect(link.state == .uncertain)
        try link.arm()
        #expect(try link.requestStart(id: "new"))
        link.didStart(id: "cancelled")
        #expect(link.state == .starting)
    }

    @Test func stoppingUsesItsOwnActionAfterInputChanges() throws {
        var correctInput = true
        var stopped = 0
        let link = DictationLink(start: {
            guard correctInput else { throw ProtocolFailure(409, "input changed") }
        }, stop: { stopped += 1 })
        try link.arm()
        try link.start(id: "A")
        correctInput = false
        link.uploaded(id: "A")
        link.drained(id: "A")
        link.drained(id: "A")
        #expect(stopped == 1)
        #expect(link.state == .ended)
        #expect(throws: ProtocolFailure.self) { try link.start(id: "B") }
    }
    @Test func optInDuplicateAndTailOrdering() throws {
        var calls = 0
        let link = DictationLink { calls += 1 }
        try link.start(id: "disabled")
        #expect(calls == 0)
        try link.arm(); try link.start(id: "A"); try link.start(id: "A")
        #expect(calls == 1)
        link.drained(id: "A") // Playback alone must not stop before the upload completes.
        link.uploaded(id: "old"); link.drained(id: "old")
        #expect(calls == 1)
        #expect(throws: ProtocolFailure.self) { try link.arm() }
        link.uploaded(id: "A"); link.drained(id: "A"); link.drained(id: "A")
        try link.start(id: "A")
        #expect(calls == 2)
        #expect(link.state == .ended)
        try link.start(id: "B")
        try link.start(id: "B")
        link.failed(id: "A"); link.drained(id: "A")
        #expect(link.state == .requested)
        #expect(calls == 3)
        link.uploaded(id: "B")
        #expect(throws: ProtocolFailure.self) { try link.start(id: "C") }
        link.drained(id: "B")
        #expect(calls == 4)
    }
    @Test func ambiguousStartIsNeverRetried() throws {
        var calls = 0
        let link = DictationLink { calls += 1; throw ProtocolFailure(503, "uncertain") }
        try link.arm()
        #expect(throws: ProtocolFailure.self) { try link.start(id: "A") }
        #expect(throws: ProtocolFailure.self) { try link.start(id: "A") }
        #expect(throws: ProtocolFailure.self) { try link.start(id: "B") }
        link.uploaded(id: "A"); link.drained(id: "A")
        #expect(calls == 1)
        #expect(link.state == .uncertain)
    }
    @Test func failedEndAndAudioFailureNeverCompensate() throws {
        var calls = 0
        let link = DictationLink { calls += 1; if calls == 2 { throw ProtocolFailure(409, "focus lost") } }
        try link.arm(); try link.start(id: "A"); link.uploaded(id: "A")
        link.drained(id: "A"); link.drained(id: "A")
        #expect(calls == 2)
        #expect(link.state == .uncertain)
        try link.arm(); try link.start(id: "B"); link.failed(id: "B")
        link.uploaded(id: "B"); link.drained(id: "B")
        #expect(calls == 3)
        #expect(link.state == .uncertain)
    }
}
