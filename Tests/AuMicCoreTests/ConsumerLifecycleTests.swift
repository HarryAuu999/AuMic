import Foundation
import Testing
@testable import AuMicCore

private final class ProbeConsumer: PCMConsumer {
    var chunks: [PCMChunk] = []
    var finishes = 0
    var cancellations = 0
    var rejectAppend = false
    func append(_ chunk: PCMChunk) throws {
        if rejectAppend { throw ProtocolFailure(503, "模拟输出不可用") }
        chunks.append(chunk)
    }
    func finish() { finishes += 1 }
    func cancel() { cancellations += 1 }
}
private func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("AuMic-consumer-\(UUID())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
}
@Test func rejectedNewOutputLeavesNoOrphanAndAllowsRetry() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    var blocked = true
    let store = try SessionStore(directory: folder, consumerFactory: { _ in
        if blocked { throw ProtocolFailure(409, "旧尾音尚未播完") }
        return ProbeConsumer()
    })
    #expect(throws: ProtocolFailure.self) { try store.create(key: UUID().uuidString, spec: AudioSpec()) }
    #expect(store.snapshots.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    blocked = false
    _ = try store.create(key: UUID().uuidString, spec: AudioSpec())
    #expect(store.snapshots.count == 1)
}
@Test func liveConsumerReceivesUniquePCMAndOneEnd() throws {
    let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
    let sink = ProbeConsumer()
    let store = try SessionStore(directory: folder, consumerFactory: { _ in sink })
    let id = try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID
    let chunk = Data(repeating: 4, count: 16000)
    _ = try store.append(id: id, sequence: 0, start: 0, frames: 8000, body: chunk)
    _ = try store.append(id: id, sequence: 0, start: 0, frames: 8000, body: chunk)
    #expect(sink.chunks.count == 1); #expect(sink.finishes == 0)
    let partial = try Data(contentsOf: URL(fileURLWithPath: store.snapshots[0].file))
    #expect(partial.count == 44 + chunk.count)
    #expect(partial.subdata(in: 40..<44) == Data([128, 62, 0, 0])) // refreshed before final stop
    let tail = Data(repeating: 8, count: 6400)
    _ = try store.append(id: id, sequence: 1, start: 8000, frames: 3200, body: tail)
    let stop = StopRequest(finalSequence: 1, totalFrames: 11200)
    _ = try store.stop(id: id, request: stop); _ = try store.stop(id: id, request: stop)
    #expect(sink.chunks.map(\.frames) == [8000, 3200])
    #expect(sink.finishes == 1); #expect(sink.cancellations == 0)
}
@Test func slowArchiveDoesNotDelayPlaybackAndHasABoundedBacklog() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let worker = DispatchQueue(label: "test.archive")
    let allowArchive = DispatchSemaphore(value: 0)
    worker.async { _ = allowArchive.wait(timeout: .now() + 3) }
    defer { allowArchive.signal(); worker.sync {} }
    let playback = ProbeConsumer()
    let store = try SessionStore(directory: folder, archiveQueue: worker, consumerFactory: { _ in playback })
    let id = try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID
    let frames = CaptureLimits.sampleRate
    let pcm = Data(repeating: 5, count: frames * 2)
    for sequence in 0..<CaptureLimits.queuedAudioSeconds {
        _ = try store.append(id: id, sequence: sequence, start: sequence * frames, frames: frames, body: pcm)
    }
    let before = try Data(contentsOf: URL(fileURLWithPath: store.snapshots[0].file))
    #expect(before == WAVConsumer.header(bytes: 0))
    #expect(playback.chunks.map(\.data) == Array(repeating: pcm, count: CaptureLimits.queuedAudioSeconds))
    #expect(throws: ProtocolFailure.self) {
        try store.append(id: id, sequence: CaptureLimits.queuedAudioSeconds,
                         start: CaptureLimits.queuedFrames, frames: 1, body: Data([1, 0]))
    }
    allowArchive.signal()
    let stop = StopRequest(finalSequence: CaptureLimits.queuedAudioSeconds - 1, totalFrames: CaptureLimits.queuedFrames)
    #expect(try store.stop(id: id, request: stop).complete)
    let final = try Data(contentsOf: URL(fileURLWithPath: store.snapshots[0].file))
    #expect(final == WAVConsumer.header(bytes: CaptureLimits.queuedFrames * 2) + Data(repeating: 5, count: CaptureLimits.queuedFrames * 2))
    #expect(playback.finishes == 1)
}

@Test func archiveWriteFailureEndsSessionAndPermitsANewRecording() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let worker = DispatchQueue(label: "test.archive.failure")
    let playback = ProbeConsumer()
    let store = try SessionStore(directory: folder, archiveQueue: worker, consumerFactory: { _ in playback })
    let id = try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID
    let events = folder.appendingPathComponent("\(id).events.jsonl")
    try FileManager.default.removeItem(at: events)
    try FileManager.default.createDirectory(at: events, withIntermediateDirectories: false)
    _ = try store.append(id: id, sequence: 0, start: 0, frames: 1, body: Data([5, 0]))
    worker.sync {}
    store.checkArchive()
    let state = try #require(store.snapshots.first)
    #expect(state.state == "failed")
    #expect(state.frames == 1)
    #expect(playback.finishes == 1)
    #expect(playback.cancellations == 0)
    #expect(throws: ProtocolFailure.self) { try store.stop(id: id, request: StopRequest(finalSequence: 0, totalFrames: 1)) }
    #expect(try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID != id)
}

@Test func deferredArchiveOpensAndFinalizesWithoutBlockingLiveAudio() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let archive = DispatchQueue(label: "test.archive.deferred")
    archive.suspend()
    var suspended = true
    defer {
        if suspended { archive.resume() }
        archive.sync {}
    }
    let playback = ProbeConsumer()
    let store = try SessionStore(directory: folder, archiveQueue: archive, deferArchiveLifecycle: true,
                                 consumerFactory: { _ in playback })
    let id = try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID
    let pcm = Data([3, 0, 5, 0])
    _ = try store.append(id: id, sequence: 0, start: 0, frames: 2, body: pcm)
    let stop = StopRequest(finalSequence: 0, totalFrames: 2)
    #expect(try !store.stop(id: id, request: stop, allowPendingArchive: true).complete)
    #expect(try !store.stop(id: id, request: stop, allowPendingArchive: true).complete)
    #expect(playback.chunks.map(\.data) == [pcm])
    #expect(playback.finishes == 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    #expect(throws: ProtocolFailure.self) {
        try store.append(id: id, sequence: 1, start: 2, frames: 2, body: pcm)
    }
    archive.resume()
    suspended = false
    archive.sync {}
    // The writer is done, but a read-only receipt must not commit the archive.
    #expect(try store.stopReceipt(id: id, request: stop)?.complete == false)
    #expect(store.isReceiving)
    #expect(try store.stop(id: id, request: stop, allowPendingArchive: true).complete)
    let file = try #require(store.snapshots.first?.file)
    #expect(try Data(contentsOf: URL(fileURLWithPath: file)) == WAVConsumer.header(bytes: 4) + pcm)
    #expect(!store.isReceiving)
}

@Test func deferredBluetoothArchiveFailureNeverReportsCompletion() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let archive = DispatchQueue(label: "test.archive.deferred.error")
    let playback = ProbeConsumer()
    let store = try SessionStore(directory: folder, archiveQueue: archive, deferArchiveLifecycle: true,
                                 consumerFactory: { _ in playback })
    let id = try store.create(key: UUID().uuidString, spec: AudioSpec(), transport: .bluetooth).sessionID
    archive.sync {}
    // Block the final rename after the file has opened successfully.
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("\(id).wav"), withIntermediateDirectories: false)
    try store.appendBluetooth(id: id, chunk: PCMChunk(sequence: 0, startFrame: 0, data: Data([5, 0])))
    try store.stopBluetooth(id: id)
    archive.sync {}
    store.checkArchive()
    let failed = try #require(store.snapshots.first)
    #expect(failed.state == "failed")
    #expect(failed.file.hasSuffix(".partial.wav"))
    #expect(failed.frames == 1)
    #expect(playback.finishes == 1)
    #expect(!store.isReceiving)
}
@Test func outputFailureRetainsPartialWAVAndReleasesSession() throws {
    let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
    let sink = ProbeConsumer(); sink.rejectAppend = true
    let store = try SessionStore(directory: folder, consumerFactory: { _ in sink })
    let id = try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID
    #expect(throws: ProtocolFailure.self) { try store.append(id: id, sequence: 0, start: 0, frames: 8000, body: Data(repeating: 0, count: 16000)) }
    let snapshot = try #require(store.snapshots.first)
    #expect(snapshot.state == "failed"); #expect(snapshot.frames == 8000)
    #expect(try Data(contentsOf: URL(fileURLWithPath: snapshot.file)).count == 44 + 16000)
    #expect(sink.cancellations == 1); #expect(sink.finishes == 0)
    #expect(try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID != id)
}
@Test func idleFailureDrainsOnlyAlreadyAcceptedAudio() throws {
    let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
    let sink = ProbeConsumer()
    let store = try SessionStore(directory: folder, consumerFactory: { _ in sink })
    let id = try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID
    _ = try store.append(id: id, sequence: 0, start: 0, frames: 8000, body: Data(repeating: 0, count: 16000))
    let afterTimeout = ContinuousClock.now.advanced(by: .seconds(CaptureLimits.receiverIdleSeconds + 1))
    store.expire(now: afterTimeout)
    store.expire(now: afterTimeout)
    #expect(sink.finishes == 1); #expect(sink.cancellations == 0)
    #expect(store.snapshots[0].state == "failed")
    #expect(throws: ProtocolFailure.self) {
        try store.stop(id: id, request: StopRequest(finalSequence: 0, totalFrames: 8000))
    }
}

@Test func explicitAbortDrainsOnceAndCannotReviveAnOlderSession() throws {
    let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
    let sink = ProbeConsumer()
    let store = try SessionStore(directory: folder, consumerFactory: { _ in sink })
    let key = UUID().uuidString
    try store.abort(creationKey: key)
    #expect(throws: ProtocolFailure.self) { try store.create(key: key, spec: AudioSpec()) }
    let activeKey = UUID().uuidString
    let id = try store.create(key: activeKey, spec: AudioSpec()).sessionID
    _ = try store.append(id: id, sequence: 0, start: 0, frames: 1, body: Data([1, 0]))
    try store.abort(creationKey: activeKey)
    try store.abort(creationKey: activeKey)
    #expect(sink.finishes == 1)
    #expect(sink.cancellations == 0)
    let next = try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID
    try store.abort(creationKey: activeKey)
    #expect(store.snapshots.first(where: { $0.sessionID == next })?.state == "receiving")
    #expect(store.snapshots.first(where: { $0.sessionID == id })?.state == "failed")
}

@Test func receiverKeepsServingAfterAThousandRecordings() throws {
    let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
    let store = try SessionStore(directory: folder)
    let firstKey = UUID().uuidString
    let lastKey = UUID().uuidString
    let stop = StopRequest(finalSequence: 0, totalFrames: 1)
    var firstID = ""
    var lastID = ""
    for index in 0...1000 {
        let key = index == 0 ? firstKey : index == 1000 ? lastKey : UUID().uuidString
        let item = try store.create(key: key, spec: AudioSpec())
        if index == 0 { firstID = item.sessionID }
        lastID = item.sessionID
        _ = try store.append(id: item.sessionID, sequence: 0, start: 0, frames: 1, body: Data([1, 0]))
        _ = try store.stop(id: item.sessionID, request: stop)
    }
    #expect(store.snapshots.count == SessionStore.recentSessionLimit)
    #expect(store.snapshot(createdWith: firstKey) == nil)
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(firstID + ".wav").path))
    #expect(try store.create(key: lastKey, spec: AudioSpec()).sessionID == lastID)
    #expect(try store.stop(id: lastID, request: stop).ack == 0)
}
