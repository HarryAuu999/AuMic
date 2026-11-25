import Foundation
import Testing
import AuMicCore
@testable import AuMicReceiver

@MainActor
struct ReceiverRecoveryTests {
    @Test(arguments: [true, false])
    func failedStartupStillExposesRecovery(badConfig: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let local = root.appendingPathComponent(".local")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = badConfig ? "{" : #"{"host":"127.0.0.1","port":18766,"token":"fixture"}"#
        try Data(config.utf8).write(to: local.appendingPathComponent("config.json"))
        // Force the real SessionStore initializer to fail even when the config decodes.
        try Data().write(to: local.appendingPathComponent("recordings"))
        try JSONEncoder().encode("original").write(to: ReceiverModel.recoveryJournal(in: root))
        var input = badConfig ? InputDevices.inputUID : "user-headset"
        var offline = true
        let model = ReceiverModel(root: root, current: { input }, select: { uid in
            if offline { throw ProtocolFailure(503, "offline") }
            input = uid
        })
        #expect(model.message.contains("启动失败"))
        #expect(model.pending)
        #expect(!ReceiverModel.canQuit(in: root))
        model.exitMode()
        if badConfig {
            #expect(model.pending)
            #expect(model.route.contains("恢复输入失败"))
            #expect(!ReceiverModel.canQuit(in: root))
            offline = false
            model.exitMode()
        }
        #expect(input == (badConfig ? "original" : "user-headset"))
        #expect(!model.pending)
        #expect(model.route.contains("已退出"))
        #expect(ReceiverModel.canQuit(in: root))
    }

    @Test func retainedReceiverMessageStaysConsistentAfterExit() throws {
        let link = DictationLink(toggle: {})
        try link.arm()
        let displayed = HTTPServer.receiverEvent("接收端在线", managed: true, link: link)
        #expect(displayed == "接收端在线")
        #expect(HTTPServer.receiverEvent(nil, managed: true, link: link).isEmpty)
        let exited = DictationLink(toggle: {})
        #expect(HTTPServer.receiverEvent(nil, managed: true, link: exited).isEmpty)
        // The view retains the last non-empty receiver event across both mode changes.
        #expect(!displayed.contains(link.detail))
    }
}
