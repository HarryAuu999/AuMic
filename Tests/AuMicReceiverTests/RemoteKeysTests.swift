import Testing
import CoreGraphics
import Foundation
@testable import AuMicReceiver

@Test func chatterflyUsesOneGlobePressWithoutMovingFocus() throws {
    let settings = ReceiverDictationSettings(bringForward: true, target: .chatterfly)
    #expect(!settings.shouldActivate)
    let pair = try DictationShortcut.keyPair(globe: true)
    #expect(pair.0.type == .flagsChanged && pair.1.type == .flagsChanged)
    #expect(pair.0.flags.contains(.maskSecondaryFn) && pair.1.flags.isEmpty)
    #expect(pair.0.getIntegerValueField(.keyboardEventKeycode) == 63)
}

import AuMicCore
@Test func returnPressIsAuthenticatedAndCanOnlyFireOnce() throws {
    let key = Data(repeating: 1, count: 32)
    let mac = try #require(ReturnChannel(key))
    let watch = try #require(ReturnChannel(key))
    let peer = UUID()
    let challenge = mac.issue(for: peer)
    let packet = try #require(watch.command(for: challenge))
    var count = 0
    #expect(mac.perform(packet, from: UUID()) { count += 1; return true } == nil)
    #expect(mac.perform(packet + Data([1]), from: peer) { count += 1; return true } == nil)
    let receipt = try #require(mac.perform(packet, from: peer) { count += 1; return true })
    #expect(watch.confirm(receipt, for: challenge))
    #expect(!watch.confirm(packet, for: challenge))
    #expect(mac.perform(packet, from: peer) { count += 1; return true } == nil)
    #expect(count == 1)
    let pair = try DictationShortcut.keyPair(globe: false)
    #expect(pair.0.type == .keyDown && pair.1.type == .keyUp)
    #expect(pair.0.flags.isEmpty && pair.1.flags.isEmpty)
    #expect(pair.0.getIntegerValueField(.keyboardEventKeycode) == 36)
}

@Test func expiredOrDisconnectedReturnNeverPosts() throws {
    let key = Data(repeating: 9, count: 32)
    let mac = try #require(ReturnChannel(key))
    let wrong = try #require(ReturnChannel(Data(repeating: 2, count: 32)))
    let peer = UUID()
    let now = ContinuousClock.now
    let challenge = mac.issue(for: peer, now: now)
    #expect(wrong.command(for: challenge) == nil)
    let command = try #require(mac.command(for: challenge))
    #expect(mac.perform(command, from: peer, now: now.advanced(by: .seconds(3))) { true } == nil)
    let fresh = try #require(mac.command(for: mac.issue(for: peer)))
    mac.invalidate(peer)
    #expect(mac.perform(fresh, from: peer) { true } == nil)
}

@Test @MainActor func unconfirmedGlobeDoesNotToggleTwice() async throws {
    let snapshot = DictationAudioSnapshot(readers: [], watchReaders: [])
    let endpoint = DictationEndpoint(trusted: { true }, activate: {}, start: { _ in 2 },
                                    stop: { _, _ in }, observe: { snapshot })
    var posts = 0
    do {
        _ = try await endpoint.startConfirmed(since: snapshot, target: .chatterfly) { posts += 1; return 2 }
        Issue.record("Cannot confirm an idle reader")
    } catch { #expect(error as? DictationStartObservationError == .idle) }
    #expect(posts == 1)
}

@Test func changingTheTargetCannotPressReturnOrBeReplayed() throws {
    let channel = try #require(ReturnChannel(Data(repeating: 4, count: 32)))
    let peer = UUID()
    let challenge = channel.issue(for: peer)
    let packet = try #require(channel.command(for: challenge, action: .chatterfly))
    var count = 0
    #expect(channel.perform(packet, from: peer) { count += 1; return true } == nil)
    // A valid command consumes its challenge even if the action is declined.
    #expect(channel.accept(packet, from: peer) { _ in true } == nil)
    let fresh = channel.issue(for: peer)
    let second = try #require(channel.command(for: fresh, action: .chatterfly))
    let reply = try #require(channel.accept(second, from: peer) { $0 == .chatterfly })
    #expect(!channel.confirm(reply, for: fresh))
    #expect(channel.confirm(reply, for: fresh, action: .chatterfly))
    #expect(channel.accept(packet, from: peer) { _ in true } == nil)
    #expect(channel.accept(second, from: peer) { _ in true } == nil)
    #expect(count == 0)
}
