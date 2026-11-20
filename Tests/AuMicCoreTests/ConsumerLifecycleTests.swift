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
@Test func idleFailureAbortsLiveOutputRatherThanDraining() throws {
    let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
    let sink = ProbeConsumer()
    let store = try SessionStore(directory: folder, consumerFactory: { _ in sink })
    let id = try store.create(key: UUID().uuidString, spec: AudioSpec()).sessionID
    _ = try store.append(id: id, sequence: 0, start: 0, frames: 8000, body: Data(repeating: 0, count: 16000))
    store.expire(now: Date().addingTimeInterval(11)); store.expire(now: Date().addingTimeInterval(12))
    #expect(sink.finishes == 0); #expect(sink.cancellations == 1)
    #expect(store.snapshots[0].state == "failed")
}
