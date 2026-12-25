import Testing
import AppKit
import AuMicCore
@testable import AuMicReceiver

private let combo = DictationKey(code: 8, modifiers: UInt64(NSEvent.ModifierFlags([.option,.control]).rawValue))
private let globalApp = DictationProfile(bundle: "fixture.global", name: "Global", scope: .global, activate: true, key: combo)
private let localApp = DictationProfile(bundle: "fixture.local", name: "Local", scope: .foreground, activate: true, key: combo)

@Test func profileSelectionPersistsByBundleAndNeverFallsBackToWrongApp() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("⌃⌥D", forKey: ReceiverDictationSettings.shortcutKey)
    defaults.set(try JSONEncoder().encode([localApp,globalApp]), forKey: DictationProfile.storage)
    for profile in [localApp,globalApp] {
        defaults.set(DictationTarget.custom(profile).rawValue, forKey: ReceiverDictationSettings.targetKey)
        let selected = ReceiverDictationSettings.saved(in: defaults)
        #expect(selected.target.bundle == profile.bundle)
        #expect(selected.shouldActivate == (profile.scope == .foreground))
        #expect(try selected.target.key(selected.shortcut) == combo)
    }
    defaults.set(Data(), forKey: DictationProfile.storage)
    #expect(!ReceiverDictationSettings.saved(in: defaults).automatic)
    defaults.set("Codex", forKey: ReceiverDictationSettings.targetKey)
    let original = ReceiverDictationSettings.saved(in: defaults)
    #expect(original.automatic && original.target == .codex && original.shortcut == "⌃⌥D")
    defaults.set(false, forKey: ReceiverDictationSettings.automaticKey)
    #expect(!ReceiverDictationSettings.saved(in: defaults).automatic)
}

@Test func profileEventsAreConstructedButNeverPosted() throws {
    #expect(combo.label == "⌃⌥C")
    let (down,up) = try combo.events()
    #expect(down.getIntegerValueField(.keyboardEventKeycode) == 8)
    #expect(down.flags == [.maskControl,.maskAlternate] && up.flags == down.flags)
    #expect(down.type == .keyDown && up.type == .keyUp)
    #expect(!DictationKey(code: 36,modifiers: combo.modifiers).valid)
    #expect(!DictationKey(code: 8,modifiers: 0).valid)
    var profile = localApp
    profile.key = .globe
    #expect(!profile.valid)
    profile.scope = .global
    #expect(profile.valid)
    #expect(try profile.key.events().0.type == .flagsChanged)
}

@Test @MainActor func unconfirmedCustomTargetNeverRetriesAToggle() async {
    let empty = DictationAudioSnapshot(readers: [], watchReaders: [])
    let endpoint = DictationEndpoint(trusted: { true }, activate: {}, start: { _ in 1 }, stop: { _,_ in }, observe: { empty })
    var presses = 0
    do {
        _ = try await endpoint.startConfirmed(since: empty, target: .custom(globalApp)) { presses += 1; return 1 }
        Issue.record("No reader was observed")
    } catch { #expect(error as? DictationStartObservationError == .idle) }
    #expect(presses == 1)
}

@Test func cannotBindQuitOrLogout() {
    let flags: NSEvent.ModifierFlags = [.command,.shift]
    #expect(!DictationKey(code: 12, modifiers: UInt64(flags.rawValue)).valid)
}

@Test func twoShortcutsForOneApplicationPersistIndependently() throws {
    var second = globalApp
    second.id = "second"
    second.name = "访谈"
    second.hold = true
    let restored = DictationProfile.list(try JSONEncoder().encode([globalApp, second]))
    #expect(restored.count == 2)
    #expect(DictationTarget.resolve("second", profiles: restored)?.holdsKey == true)
    #expect(DictationTarget.resolve("app:fixture.global", profiles: restored)?.holdsKey == false)
    var codex = DictationProfile.presets()[0]
    codex.key = combo
    #expect(try DictationTarget.resolve("Codex", profiles: [codex])?.key("⇧⌘D") == combo)
}

@Test @MainActor func heldShortcutNeverRepeatsDownOrRelease() throws {
    let held = HeldShortcut()
    var events: [String] = []
    try held.begin(down: { events.append("down") }, up: { events.append("up") })
    #expect(throws: ProtocolFailure.self) { try held.begin(down: { events.append("extra") }, up: {}) }
    #expect(events == ["down"])
    held.finish()
    held.finish()
    #expect(events == ["down","up"])
}

@Test func encryptedWatchProfilePagesKeepLongNamesAndRejectStaleCommands() throws {
    let channel = try #require(ReturnChannel(Data(repeating: 5,count: 32)))
    let choices = (1...30).map { WatchChoice("test-\($0)", "西瓜 · 会议纪要与访谈整理 · \($0)") }
    let pages = channel.pages(choices, active: choices.last)
    #expect(pages.count > 1)
    #expect(pages.flatMap(\.items) == choices)
    #expect(pages.last?.next == nil)
    for page in pages {
        let sealed = try channel.seal(page, binding: Data([8]))
        #expect(sealed.count < 512)
        #expect(try channel.openPage(sealed, binding: Data([8])) == page)
        #expect(throws: (any Error).self) { try channel.openPage(sealed, binding: Data([4])) }
    }
    let peer = UUID()
    let command = try #require(channel.profileCommand(choices[0].id, challenge: channel.issue(for: peer)))
    #expect(channel.acceptProfile(command, peer: peer, options: [choices[1].id]) { _ in pages[0] } == nil)
    #expect(channel.accept(command, from: peer) { _ in true } == nil)
    let reply = try #require(channel.acceptProfile(command, peer: peer, options: [choices[0].id]) { _ in pages[0] })
    #expect(try channel.openPage(reply, binding: command) == pages[0])
    #expect(channel.acceptProfile(command, peer: peer, options: [choices[0].id]) { _ in pages[0] } == nil)
}

@Test @MainActor func foregroundPolicyHonorsScopeAndConsent() {
    #expect(!ReceiverDictationSettings(target: .custom(globalApp)).shouldActivate)
    #expect(ReceiverDictationSettings(target: .custom(localApp)).shouldActivate)
    #expect(!ReceiverDictationSettings(bringForward: false, target: .codex).shouldActivate)
    #expect(ReceiverDictationSettings(bringForward: true, target: .codex).shouldActivate)
}

// Explicitly opt in only on an idle development Mac. No shortcut or editor access.
@Test(.enabled(if: ProcessInfo.processInfo.environment["AUMIC_FOCUS_PROBE"] == "1"))
@MainActor func foregroundProbeWithoutKeys() async throws {
    let workspace = NSWorkspace.shared
    let target = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first)
    let source = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.harry.aumic.mac").first)
    let url = try #require(source.bundleURL)
    _ = try await workspace.openApplication(at: url, configuration: .init())
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while workspace.frontmostApplication?.processIdentifier != source.processIdentifier, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(workspace.frontmostApplication?.processIdentifier == source.processIdentifier)
    try await DictationShortcut.activateExistingTarget(.codex)
    #expect(workspace.frontmostApplication?.processIdentifier == target.processIdentifier)
}
