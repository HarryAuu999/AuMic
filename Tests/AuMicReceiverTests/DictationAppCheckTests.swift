import Foundation
import Testing
@testable import AuMicReceiver

@Test @MainActor func dictationAppAlreadyRunningAndManualSkipPrompt() async throws {
    let check = DictationAppCheck(running: { _ in true }, confirm: { _,_ in
        Issue.record("unexpected prompt"); return false
    }, launch: { _ in Issue.record("unexpected launch") })
    #expect(try await check.allow(nil, for: .enable))
    #expect(try await check.allow(.codex, for: .enable))
}

@Test @MainActor func dictationAppCancelAndLaunch() async throws {
    var running = false
    var consent = false
    var launches = [String]()
    let check = DictationAppCheck(running: { _ in running }, confirm: { name, intent in
        #expect(name == "Chatterfly")
        #expect(intent.button == "启动并开启手表收音")
        return consent
    }, launch: { launches.append($0); running = true })
    let cancelled = try await check.allow(.chatterfly, for: .enable)
    #expect(!cancelled && launches.isEmpty)
    consent = true
    #expect(try await check.allow(.chatterfly, for: .enable))
    #expect(launches == ["com.tencent.inputmethod.chatterfly"])
}

@Test @MainActor func dictationAppCustomUsesBoundAppAndRejectsMissingProcess() async {
    let profile = DictationProfile(bundle: "example.watermelon", name: "工作配置", application: "西瓜",
                                   scope: .global, activate: false, key: .globe)
    let check = DictationAppCheck(running: { _ in false }, confirm: { name, _ in
        #expect(name == "西瓜"); return true
    }, launch: { #expect($0 == "example.watermelon") })
    do {
        _ = try await check.allow(.custom(profile), for: .change)
        Issue.record("unconfirmed process accepted")
    } catch { #expect(error is CocoaError) }
}
