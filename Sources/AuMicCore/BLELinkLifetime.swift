import Foundation

/// Only these values are discarded at the boundary between two recordings.
struct BLERecordingState {
    var ready = false
    var complete = false
    var receiverSessionID: String?
    var awaitingAbortResponse = false
    var pending = Data()
    var encoder = BLEADPCM.Encoder()
    var encodedBytes = 0
    var sentFrames = 0
    var capturedFrames = 0
    var progress = BLEProgress()
    var startupReadiness: BLEStartupReadiness?
    var progressReads = 0
    var lastBlockedProgressReadFrame: Int?
    var pendingStop = false
    var stoppedAt: ContinuousClock.Instant?
    var finishSentAt: ContinuousClock.Instant?
    var peakQueueFrames = 0
    var stopToAckMS = 0
    var writeReadyCallbacks = 0
    var writeBlockedSince: ContinuousClock.Instant?

    var acceptsStatus: Bool { ready && !complete }

    mutating func recycle() -> Bool {
        guard ready, complete, pending.isEmpty, progressReads == 0, !awaitingAbortResponse else { return false }
        self = Self()
        return true
    }
}

/// One transport lifetime per manager. A cancelled task cannot consume a new
/// subscription or release a later operation. A write permit is never replayed.
struct BLELinkLifetime {
    private(set) var generation = UUID()
    private(set) var subscribed = false
    private(set) var operation: UUID?
    private var wrote = false

    mutating func invalidate() { self = Self() }
    mutating func subscribe(_ id: UUID) {
        if generation == id { subscribed = true }
    }
    mutating func reserve() -> UUID? {
        guard subscribed, operation == nil else { return nil }
        let id = UUID()
        operation = id
        wrote = false
        return id
    }
    mutating func authorizeWrite(_ id: UUID) -> Bool {
        guard operation == id, !wrote else { return false }
        wrote = true
        return true
    }
    mutating func abandon(_ id: UUID) -> Bool {
        guard operation == id else { return false }
        invalidate()
        return true
    }
    mutating func finish(_ id: UUID) {
        if operation == id { operation = nil }
    }
}
