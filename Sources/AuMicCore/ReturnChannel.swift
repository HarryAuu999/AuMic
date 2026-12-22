import Foundation
import CryptoKit

/// One development Watch/Mac pair per random secret. Confined to the receiver queue
/// or a single Watch operation. Only Return and explicit listening targets are representable.
public final class ReturnChannel {
    public enum Action: UInt8, CaseIterable, Sendable {
        case enter = 2, codex = 4, chatterfly = 6, manual = 8
    }
    public static let mode = "979DB48A-E213-4A8A-940D-74A9B96EBC0C"
    public static let control = "979DB48A-E213-4A8A-940D-74A9B96EBC0A"
    public static let receipt = "979DB48A-E213-4A8A-940D-74A9B96EBC0B"
    private let key: SymmetricKey
    private var pending: [UUID: (Data, ContinuousClock.Instant)] = [:]

    public init?(_ data: Data) {
        guard data.count == 32 else { return nil }
        key = SymmetricKey(data: data)
    }

    private func tag(_ purpose: UInt8, _ bytes: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data([purpose]) + bytes, using: key))
    }
    public func issue(for peer: UUID, now: ContinuousClock.Instant = .now) -> Data {
        pending = pending.filter { $0.value.1 > now }
        guard pending.count < 8 else { return Data() }
        let nonce = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let challenge = nonce + tag(1, nonce).prefix(16)
        pending[peer] = (challenge, now.advanced(by: .seconds(2)))
        return challenge
    }
    public func invalidate(_ peer: UUID) { pending[peer] = nil }

    public func command(for challenge: Data, action: Action = .enter) -> Data? {
        guard challenge.count == 32, challenge.suffix(16) == tag(1, challenge.prefix(16)).prefix(16) else { return nil }
        return tag(action.rawValue, challenge)
    }

    public func perform(_ packet: Data, from peer: UUID, now: ContinuousClock.Instant = .now,
                        post: () -> Bool) -> Data? {
        accept(packet, from: peer, now: now) { $0 == .enter && post() }
    }

    public func accept(_ packet: Data, from peer: UUID, now: ContinuousClock.Instant = .now,
                       execute: (Action) -> Bool) -> Data? {
        guard let (challenge, deadline) = pending[peer], now < deadline, packet.count == 32,
              let action = Action.allCases.first(where: {
                HMAC<SHA256>.isValidAuthenticationCode(packet, authenticating: Data([$0.rawValue]) + challenge, using: key)
              }) else { return nil }
        invalidate(peer)
        guard execute(action) else { return nil }
        return tag(action.rawValue + 1, challenge)
    }

    public func confirm(_ receipt: Data, for challenge: Data, action: Action = .enter) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(receipt, authenticating: Data([action.rawValue + 1]) + challenge, using: key)
    }
}

// Profile names are private. The legacy mode byte stays first. Pages are bound
// to a revision, and a stale selection can never be interpreted as Return.
public struct WatchChoice: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public init(_ identity: String, _ name: String) {
        id = Data(SHA256.hash(data: Data(identity.utf8)).prefix(12)).base64EncodedString()
        self.name = name
    }
}
public struct WatchPage: Codable, Sendable, Equatable {
    public let active: WatchChoice?
    public let items: [WatchChoice]
    public let next: String?
}
extension ReturnChannel {
    public func pages(_ entries: [WatchChoice], active: WatchChoice?) -> [WatchPage] {
        let rev = WatchChoice(entries.map(\.id).joined(), "").id
        var result = [WatchPage]()
        var offset = 0
        repeat {
            var batch = [WatchChoice]()
            while offset < entries.count {
                let trial = batch + [entries[offset]]
                let sample = WatchPage(active: result.isEmpty ? active : nil, items: trial, next: "page:\(rev):\(entries.count)")
                guard let bytes = try? JSONEncoder().encode(sample), bytes.count <= 460 else { break }
                batch = trial
                offset += 1
            }
            if batch.isEmpty && !result.isEmpty { break }
            result.append(WatchPage(active: result.isEmpty ? active : nil, items: batch,
                                    next: offset < entries.count ? "page:\(rev):\(result.count+1)" : nil))
        } while offset < entries.count
        return result
    }
    private var pageKey: SymmetricKey { SymmetricKey(data: tag(14, Data("AuMic.profile.v1".utf8))) }
    public func seal(_ page: WatchPage, binding: Data) throws -> Data {
        try ChaChaPoly.seal(JSONEncoder().encode(page), using: pageKey, authenticating: binding).combined
    }
    public func openPage(_ data: Data, binding: Data) throws -> WatchPage {
        let plain = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: data), using: pageKey, authenticating: binding)
        return try JSONDecoder().decode(WatchPage.self, from: plain)
    }
    public func profileCommand(_ token: String, challenge: Data) -> Data? {
        guard challenge.count == 32, challenge.suffix(16) == tag(1,challenge.prefix(16)).prefix(16) else { return nil }
        return tag(10, challenge + Data(token.utf8))
    }
    public func acceptProfile(_ packet: Data, peer: UUID, options: [String], execute: (String) -> WatchPage?) -> Data? {
        guard let (challenge, deadline) = pending[peer], ContinuousClock.now < deadline, packet.count == 32,
              let token = options.first(where: { HMAC<SHA256>.isValidAuthenticationCode(packet,
                authenticating: Data([10]) + challenge + Data($0.utf8), using: key) }) else { return nil }
        invalidate(peer)
        guard let page = execute(token) else { return nil }
        return try? seal(page, binding: packet)
    }
}
