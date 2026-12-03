import Foundation
import Testing
@testable import AuMicCore

struct InputModeTests {
    @Test func oldWatcherCannotRestoreANewerSwitchAndConfigCanChange() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = directory.appendingPathComponent("input-recovery.json")
        var input = "original"
        var generations: [UUID] = []
        func mode(_ target: String) -> InputMode {
            InputMode(journal: journal, target: target, current: { input }, select: { input = $0 },
                      beforeSwitch: {
                          #expect(input == "original")
                          generations.append($0)
                      })
        }
        try mode("virtual-a").prepare()
        try mode("edited-config").restore(generation: try #require(generations.last))
        #expect(input == "original")
        try mode("virtual-b").prepare()
        try mode("edited-config").restore(generation: try #require(generations.first))
        #expect(input == "virtual-b")
        #expect(mode("edited-config").pending)
        try mode("edited-config").restore()
        #expect(input == "original")
        #expect(!mode("edited-config").pending)
    }

    @Test func watcherStartupFailureLeavesTheMicrophoneUnchanged() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var input = "original"
        let mode = InputMode(journal: directory.appendingPathComponent("input-recovery.json"), target: "virtual",
                             current: { input }, select: { input = $0 },
                             beforeSwitch: { _ in throw ProtocolFailure(503, "watcher not launched") })
        #expect(throws: ProtocolFailure.self) { try mode.prepare() }
        #expect(input == "original")
        #expect(!mode.pending)
    }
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
