import Foundation
import Testing
@testable import AuMicCore

struct DictationLinkTests {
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
