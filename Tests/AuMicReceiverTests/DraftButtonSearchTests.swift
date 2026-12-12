import Testing
@testable import AuMicReceiver

@Test func draftSendSearchStartsAtComposerAndSkipsChatHistory() {
    let parents = ["editor": "field", "field": "composer", "composer": "web"]
    let children = [
        "field": ["editor"],
        "composer": ["field", "actions"],
        "actions": ["mic", "send"],
        "web": ["history", "composer"]
    ]
    let result = DraftButtonSearch.find(from: "editor", deadline: .now.advanced(by: .seconds(1)),
        parent: { parents[$0] }, children: { children[$0] ?? [] },
        isCandidate: { $0 == "send" || $0 == "history" }, isOtherEditor: { _ in false }, isBoundary: { $0 == "web" })
    guard case .found("send") = result else {
        Issue.record("Expected only the composer send button")
        return
    }
}

@Test func draftSendSearchRejectsAmbiguousComposerAndNeverSearchesChatHistory() {
    let parents = ["editor": "composer", "composer": "web"]
    let children = ["composer": ["editor", "send", "sendAgain"], "web": ["historySend", "composer"]]
    let ambiguous = DraftButtonSearch.find(from: "editor", deadline: .now.advanced(by: .seconds(1)),
        parent: { parents[$0] }, children: { children[$0] ?? [] },
        isCandidate: { $0.hasPrefix("send") }, isOtherEditor: { _ in false }, isBoundary: { $0 == "web" })
    guard case .ambiguous = ambiguous else {
        Issue.record("Expected ambiguous buttons to be rejected")
        return
    }
    let missing = DraftButtonSearch.find(from: "editor", deadline: .now.advanced(by: .seconds(1)),
        parent: { parents[$0] }, children: { children[$0] ?? [] },
        isCandidate: { $0 == "historySend" }, isOtherEditor: { _ in false }, isBoundary: { $0 == "web" })
    guard case .missing = missing else {
        Issue.record("Expected the button outside the composer to be ignored")
        return
    }
}

@Test func draftSendCannotChooseAnotherEditorsButton() {
    let parents = ["editor": "emptyComposer", "emptyComposer": "group"]
    let children = ["emptyComposer": ["editor"], "group": ["emptyComposer", "otherComposer"],
                    "otherComposer": ["send", "otherEditor"]]
    let result = DraftButtonSearch.find(from: "editor", deadline: .now.advanced(by: .seconds(1)),
        parent: { parents[$0] }, children: { children[$0] ?? [] },
        isCandidate: { $0 == "send" }, isOtherEditor: { $0 == "otherEditor" }, isBoundary: { _ in false })
    guard case .ambiguous = result else {
        Issue.record("A button in a different composer must not be pressed")
        return
    }
}
