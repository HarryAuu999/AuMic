import Testing
import AuMicCore

struct TargetActivationTests {
    @Test func activateOnlyForFirstStart() throws {
        var events: [String] = []
        let link = DictationLink(beforeStart: { events.append("activate") }, toggle: { events.append("toggle") })
        try link.arm()
        try link.start(id: "A")
        try link.start(id: "A")
        link.uploaded(id: "A")
        link.drained(id: "A")
        #expect(events == ["activate", "toggle", "toggle"])
    }

    @Test func failedActivationCannotPostOrRetry() throws {
        var toggles = 0
        let link = DictationLink(beforeStart: { throw ProtocolFailure(409, "not active") }, toggle: { toggles += 1 })
        try link.arm()
        #expect(throws: ProtocolFailure.self) { try link.start(id: "A") }
        #expect(throws: ProtocolFailure.self) { try link.start(id: "A") }
        link.uploaded(id: "A")
        link.drained(id: "A")
        #expect(toggles == 0)
    }
}
