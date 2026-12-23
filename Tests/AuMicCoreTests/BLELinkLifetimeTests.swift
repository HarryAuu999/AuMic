import Foundation
import Testing
@testable import AuMicCore

@Test func r3CancelPreparationAndReconnect() throws {
    var link = BLELinkLifetime()
    let cancelled = link.generation
    link.invalidate()
    link.subscribe(cancelled)
    #expect(!link.subscribed)
    #expect(link.reserve() == nil)
    link.subscribe(link.generation)
    let oldToken = link.reserve()
    let old = try #require(oldToken)
    link.invalidate()
    #expect(link.authorizeWrite(old) == false)
    link.subscribe(link.generation)
    let currentToken = link.reserve()
    let current = try #require(currentToken)
    link.finish(old)
    #expect(link.abandon(old) == false)
    #expect(link.authorizeWrite(current) == true)
}

@Test(arguments: [false, true])
func r3AmbiguousControlNeverReplays(afterWrite: Bool) throws {
    var link = BLELinkLifetime()
    link.subscribe(link.generation)
    let oldToken = link.reserve()
    let old = try #require(oldToken)
    var writes = [UUID]()
    if afterWrite && link.authorizeWrite(old) { writes.append(old) }
    #expect(link.abandon(old) == true)
    #expect(link.reserve() == nil)
    link.subscribe(link.generation)
    if link.authorizeWrite(old) { writes.append(old) }
    #expect(writes == (afterWrite ? [old] : []))
    let nextToken = link.reserve()
    let next = try #require(nextToken)
    #expect(link.reserve() == nil)
    for id in [old, next, next] where link.authorizeWrite(id) { writes.append(id) }
    #expect(writes == (afterWrite ? [old, next] : [next]))
}

@Test func r3RecordingBoundaryKeepsOnlyUnambiguousLink() throws {
    var audio = BLERecordingState()
    for count in [16, 32] {
        #expect(!audio.acceptsStatus && audio.sentFrames == 0 && audio.receiverSessionID == nil)
        audio.ready = true
        #expect(audio.acceptsStatus)
        audio.capturedFrames = count
        audio.sentFrames = count
        try audio.progress.receive(count, sent: count, at: .now)
        audio.stoppedAt = .now
        #expect(audio.recycle() == false)
        audio.complete = true
        audio.receiverSessionID = UUID().uuidString
        #expect(!audio.acceptsStatus)
        var ambiguous = audio
        ambiguous.progressReads = 1
        #expect(ambiguous.recycle() == false)
        #expect(audio.recycle() == true)
        #expect(!audio.acceptsStatus && audio.stoppedAt == nil && audio.progress.acknowledgedFrames == 0)
    }
}
