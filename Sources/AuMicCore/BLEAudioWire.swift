import CryptoKit
import Foundation

/// Retry service discovery before any recording request has been written.
public enum BLELinkPreparation {
    public static func prepare(until deadline: ContinuousClock.Instant,
                               isolation: isolated (any Actor)? = #isolation,
                               attempt: (ContinuousClock.Instant) async throws -> Void) async throws {
        let firstDeadline = min(deadline, ContinuousClock.now.advanced(by: .seconds(4)))
        do {
            try await attempt(firstDeadline)
        } catch let error as ProtocolFailure where error.status == 504 && ContinuousClock.now < deadline {
            try Task.checkCancellation()
            try await attempt(deadline)
        }
    }
}

/// Cumulative receipts can arrive from a notification or an explicit GATT read.
public struct BLEProgress: Sendable {
    public private(set) var acknowledgedFrames = 0
    public private(set) var lastAdvance = ContinuousClock.now
    private var lastRead: ContinuousClock.Instant?
    private static let readInterval: Duration = .milliseconds(500)

    public init() {}

    /// A delayed receipt for a few startup packets does not establish usable throughput.
    public static func readyForSpeech(acknowledgedFrames: Int, queuedFrames: Int) -> Bool {
        acknowledgedFrames > 0 && queuedFrames <= CaptureLimits.sampleRate
    }

    public mutating func beginWaiting(at now: ContinuousClock.Instant) {
        lastAdvance = now
    }

    public mutating func shouldRead(at now: ContinuousClock.Instant) -> Bool {
        guard lastAdvance.duration(to: now) >= Self.readInterval,
              lastRead.map({ $0.duration(to: now) >= Self.readInterval }) ?? true else { return false }
        lastRead = now
        return true
    }

    public mutating func receive(_ frames: Int, sent: Int, at now: ContinuousClock.Instant) throws {
        guard frames >= 0, frames <= sent else { throw ProtocolFailure(409, "蓝牙确认帧数无效") }
        guard frames > acknowledgedFrames else { return }
        acknowledgedFrames = frames
        lastAdvance = now
    }
}

public enum BLEAudioWire {
    public static let microphoneRecoveryRequired: UInt8 = 1
    public enum Kind: UInt8 {
        case begin = 1, stopped = 3, finish = 4
        // Values 2 and 5 are reserved. Existing ADPCM Watch builds keep their wire numbers.
        case progress = 6, complete = 7, failed = 8, adpcm = 9, abort = 10
    }

    public static let stream = "2247B2E6-6BD0-4F3E-AD3B-F5C33BD5CA27"
    public static let status = "FD447846-7BB5-49FD-9128-9406A04E224C"
    public static let headerSize = 5
    public static let maxFrames = (Int(UInt32.max) - 36) / 2
    public static let ackInterval = 1_600

    public static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)
    }

    public static func service(token: String) -> String {
        let hex = SHA256.hash(data: Data(("AuMic BLE live v2 " + token).utf8))
            .prefix(16).map { String(format: "%02x", $0) }
        return [hex[0..<4], hex[4..<6], hex[6..<8], hex[8..<10], hex[10..<16]]
            .map { $0.joined() }.joined(separator: "-")
    }

    public static func begin(token: String) -> Data {
        var data = Data([Kind.begin.rawValue])
        // The legacy handshake prefix is part of the wire format.
        data.append(contentsOf: SHA256.hash(data: Data(("AuMic BLE test " + token).utf8)).prefix(16))
        return data
    }

    public static func packet(_ kind: Kind, _ value: Int, payload: Data = Data()) -> Data {
        var data = Data([kind.rawValue])
        var field = UInt32(value).littleEndian
        withUnsafeBytes(of: &field) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    public static func sessionPayload(_ id: String) -> Data {
        guard let id = UUID(uuidString: id) else { return Data() }
        return withUnsafeBytes(of: id.uuid) { Data($0) }
    }

    public static func sessionID(from payload: Data) -> String? {
        guard payload.count == 16 else { return nil }
        let b = Array(payload)
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])).uuidString
    }

    public static func read(_ data: Data) throws -> (kind: Kind, value: Int, payload: Data) {
        guard data.count >= headerSize, let first = data.first, let kind = Kind(rawValue: first) else {
            throw ProtocolFailure(400, "蓝牙数据包格式无效")
        }
        let value = data.dropFirst().prefix(4).enumerated().reduce(0) {
            $0 | (Int($1.element) << ($1.offset * 8))
        }
        return (kind, value, Data(data.dropFirst(headerSize)))
    }
}
