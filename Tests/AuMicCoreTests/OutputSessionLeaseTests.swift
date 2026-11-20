import Foundation
import Testing
@testable import AuMicCore

struct OutputSessionLeaseTests {
    @Test func uploadedSessionKeepsExclusiveOutputThroughDrain() throws {
        var lease = OutputSessionLease()
        try lease.reserve(id: "A")
        for state in [OutputSessionLease.PlaybackState.buffering, .playing, .draining] {
            lease.observe(id: "A", state: state)
            #expect(throws: ProtocolFailure.self) { try lease.reserve(id: "B") }
            #expect(lease.currentID == "A")
        }
        lease.observe(id: "A", state: .drained)
        try lease.reserve(id: "B")
        #expect(lease.currentID == "B")
    }
    @Test func failedStartAndLateOldCompletionCannotUnlockNextSession() throws {
        var lease = OutputSessionLease()
        try lease.reserve(id: "failed-start")
        lease.observe(id: "failed-start", state: .failed)
        try lease.reserve(id: "new")
        lease.observe(id: "failed-start", state: .drained)
        lease.observe(id: "failed-start", state: .failed)
        #expect(lease.currentID == "new")
        #expect(throws: ProtocolFailure.self) { try lease.reserve(id: "third") }
        lease.observe(id: "new", state: .drained)
        try lease.reserve(id: "third")
        #expect(lease.currentID == "third")
    }
}

private final class EmptyConsumer: PCMConsumer {
    func append(_ chunk: PCMChunk) {}
    func finish() {}
    func cancel() {}
}
extension OutputSessionLeaseTests {
    @Test func rejectedNewOutputLeavesNoOrphanAndAllowsRetry() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AuMic-admission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        var blocked = true
        let store = try SessionStore(directory: directory, consumerFactory: { _ in
            if blocked { throw ProtocolFailure(409, "旧尾音尚未播完") }
            return EmptyConsumer()
        })
        #expect(throws: ProtocolFailure.self) { try store.create(key: UUID().uuidString, spec: AudioSpec()) }
        #expect(store.snapshots.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        blocked = false
        _ = try store.create(key: UUID().uuidString, spec: AudioSpec())
        #expect(store.snapshots.count == 1)
    }
}
