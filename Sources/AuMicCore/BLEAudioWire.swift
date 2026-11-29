import CryptoKit
import Foundation

public enum BLEAudioWire {
    public enum Kind: UInt8 {
        case begin = 1, audio, stopped, finish, ready, progress, complete, failed, adpcm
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
