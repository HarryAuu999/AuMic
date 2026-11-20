import Foundation
import Testing
@testable import AuMicCore

struct InputModeTests {
    @Test func restartAndDuplicatePreserveOriginal() throws {
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var input = "mic"
        func make() -> InputMode { InputMode(journal: journal, target: "watch", current: { input }, select: { input = $0 }) }
        try make().prepare()
        #expect(input == "watch")
        #expect(throws: ProtocolFailure.self) { try make().prepare() }
        try make().restore()
        #expect(input == "mic")
        #expect(!make().pending)
    }
    @Test func userSelectionWins() throws {
        var input = "mic"
        let mode = InputMode(journal: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), target: "watch", current: { input }, select: { input = $0 })
        try mode.prepare()
        input = "headset"
        try mode.restore()
        #expect(input == "headset")
    }
    @Test func partialFailureRollsBackAndOfflineRecoveryCanRetry() throws {
        var input = "mic"
        var offline = true
        let mode = InputMode(journal: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), target: "watch", current: { input }, select: { uid in
            if uid == "mic", offline { throw ProtocolFailure(503, "offline") }
            input = uid
            if uid == "watch" { throw ProtocolFailure(503, "after switch") }
        })
        #expect(throws: ProtocolFailure.self) { try mode.prepare() }
        #expect(mode.pending)
        offline = false
        try mode.restore()
        #expect(input == "mic")
        #expect(!mode.pending)
    }
}
