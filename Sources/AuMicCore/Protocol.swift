import CryptoKit
import Foundation

public struct ProtocolFailure: Error, LocalizedError, Sendable {
    public let status: Int
    public let message: String
    public init(_ status: Int, _ message: String) { self.status = status; self.message = message }
    public var errorDescription: String? { message }
}
public struct AudioSpec: Codable, Equatable, Sendable {
    public var format = "PCM16LE"
    public var sampleRate = CaptureLimits.sampleRate
    public var channels = 1
    public init() {}
}
public struct SessionCreated: Codable, Sendable { public let sessionID: String }
public struct Acknowledgement: Codable, Sendable {
    public let ack: Int
    public let totalFrames: Int
    public let complete: Bool
    public init(ack: Int, totalFrames: Int, complete: Bool) {
        self.ack = ack; self.totalFrames = totalFrames; self.complete = complete
    }
}
public struct StopRequest: Codable, Sendable {
    public let finalSequence: Int
    public let totalFrames: Int
    public init(finalSequence: Int, totalFrames: Int) { self.finalSequence = finalSequence; self.totalFrames = totalFrames }
}
public struct Health: Codable, Sendable {
    public static let addressChallengeHeader = "X-AuMic-Address-Challenge"
    public let protocolVersion: Int
    public let available: Bool
    public let addressProof: Data?
    public init(available: Bool, addressProof: Data? = nil) {
        protocolVersion = 1; self.available = available; self.addressProof = addressProof
    }
    public static func proveAddress(_ challenge: UUID, token: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: addressMessage(challenge), using: addressKey(token)))
    }
    public func confirmsAddress(_ challenge: UUID, token: String) -> Bool {
        guard let addressProof else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(addressProof, authenticating: Self.addressMessage(challenge), using: Self.addressKey(token))
    }
    private static func addressMessage(_ challenge: UUID) -> Data {
        Data("AuMic Wi-Fi address v1:\(challenge.uuidString)".utf8)
    }
    private static func addressKey(_ token: String) -> SymmetricKey {
        SymmetricKey(data: Data(token.utf8))
    }
}
public struct PCMChunk: Sendable, Equatable {
    public let sequence: Int
    public let startFrame: Int
    public let data: Data
    public var frames: Int { data.count / 2 }
    public init(sequence: Int, startFrame: Int, data: Data) {
        self.sequence = sequence; self.startFrame = startFrame; self.data = data
    }
}
public struct PCMChunker: Sendable {
    private var pending = Data()
    private var sequence = 0
    public private(set) var totalFrames = 0
    public let framesPerChunk: Int
    public init(milliseconds: Int = 500) {
        precondition([200, 250, 500, 1000].contains(milliseconds))
        framesPerChunk = milliseconds * 16
    }
    public mutating func append(_ pcm: Data, final: Bool = false) throws -> [PCMChunk] {
        guard pcm.count.isMultiple(of: 2) else { throw ProtocolFailure(400, "PCM字节数必须为偶数") }
        pending.append(pcm)
        var result: [PCMChunk] = []
        while pending.count >= framesPerChunk * 2 || (final && !pending.isEmpty) {
            let count = min(pending.count, framesPerChunk * 2)
            result.append(PCMChunk(sequence: sequence, startFrame: totalFrames, data: Data(pending.prefix(count))))
            pending.removeFirst(count)
            totalFrames += count / 2; sequence += 1
        }
        return result
    }
    public var finalSequence: Int { sequence - 1 }
}
public struct QueueBudget: Sendable {
    public private(set) var frames = 0
    public private(set) var highWater = 0
    public init() {}
    public mutating func reserve(_ count: Int) throws {
        guard count > 0, count <= CaptureLimits.queuedFrames - frames else {
            throw ProtocolFailure(503, "上传积压超过\(CaptureLimits.queuedAudioSeconds)秒，请检查网络后重新开始")
        }
        frames += count; highWater = max(highWater, frames)
    }
    public mutating func release(_ count: Int) { frames -= count }
}

public struct HTTPRequest: Sendable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data
}
/// Parses one HTTP request. Never infer a request boundary from a TCP receive.
public struct HTTPRequestParser: Sendable {
    private var bytes = Data()
    private var headerEnd: Int?
    private var length = 0
    public init() {}
    public mutating func append(_ data: Data) throws -> HTTPRequest? {
        bytes.append(data)
        guard bytes.count <= 66000 else { throw ProtocolFailure(413, "请求过大") }
        if headerEnd == nil {
            guard let range = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                guard bytes.count <= 8192 else { throw ProtocolFailure(431, "请求头过大") }; return nil
            }
            headerEnd = range.upperBound
        }
        let end = headerEnd!
        guard end <= 8192, let text = String(data: bytes.prefix(end - 4), encoding: .utf8) else {
            throw ProtocolFailure(400, "无效HTTP头")
        }
        let lines = text.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3, first[2] == "HTTP/1.1", first[1].hasPrefix("/") else { throw ProtocolFailure(400, "无效请求行") }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw ProtocolFailure(400, "无效请求头") }
            let key = line[..<colon].lowercased()
            guard headers[key] == nil else { throw ProtocolFailure(400, "重复请求头") }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil else { throw ProtocolFailure(400, "不支持分块HTTP编码") }
        if let value = headers["content-length"] {
            guard !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(value), n <= 56000 else { throw ProtocolFailure(413, "无效请求长度") }
            length = n
        } else if first[0] == "POST" { throw ProtocolFailure(411, "缺少Content-Length") }
        guard bytes.count >= end + length else { return nil }
        guard bytes.count == end + length else { throw ProtocolFailure(400, "不支持流水线或多余数据") }
        return HTTPRequest(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(bytes.suffix(length)))
    }
}
