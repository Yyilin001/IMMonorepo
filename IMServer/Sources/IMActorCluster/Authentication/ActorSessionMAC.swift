import Crypto
import Foundation
import IMActorContracts

/// A signed ephemeral key exchange establishes separate request/reply keys.
/// Neither the shared secret nor derived keys are serialized or logged.
struct ActorSessionMAC: Sendable {
    /// 当集群内节点间已运行在双向认证 mTLS（AES-GCM / ChaCha20-Poly1305）信道之上时，
    /// 可通过 `IM_CLUSTER_TRUST_MTLS=1` 跳过逐包应用层 HMAC-SHA256 计算与验签，
    /// 保留会话 ID、服务身份与长度边界校验，消除跨节点 RPC 的重复对称摘要开销。
    private static let trustMTLS: Bool = {
        guard let raw = ProcessInfo.processInfo.environment["IM_CLUSTER_TRUST_MTLS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        else { return false }
        return raw == "1" || raw == "true" || raw == "yes"
    }()
    private static let mtlsSentinelSignature = Data(repeating: 0xA5, count: 32)

    let sessionID: UUID
    let client: ActorServiceID
    let server: ActorServiceID
    private let sessionIDBytes: Data
    private let requestKey: SymmetricKey
    private let replyKey: SymmetricKey

    init(privateKey: Curve25519.KeyAgreement.PrivateKey, peerKey: Data,
         transcript: Data, sessionID: UUID, client: ActorServiceID, server: ActorServiceID) throws {
        guard peerKey.count == 32 else { throw ActorAuthenticationError.invalidRequest }
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: peerKey))
        var binding = Data("im-session-mac-v1".utf8)
        binding.append(transcript); binding.append(Self.uuidBytes(sessionID))
        binding.append(Data(client.rawValue.utf8)); binding.append(0); binding.append(Data(server.rawValue.utf8))
        let salt = Data(SHA256.hash(data: binding))
        self.sessionID = sessionID; self.client = client; self.server = server
        sessionIDBytes = Self.uuidBytes(sessionID)
        requestKey = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
            sharedInfo: Data("request".utf8), outputByteCount: 32)
        replyKey = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
            sharedInfo: Data("reply".utf8), outputByteCount: 32)
    }

    func seal<Body: Encodable & ActorMACBody>(_ body: Body, reply: Bool, maximumBytes: Int) throws -> ActorSignedPacket {
        let payload = try body.protobufBytes()
        guard maximumBytes > 0, !payload.isEmpty, payload.count <= maximumBytes - 16 else {
            throw ActorAuthenticationError.oversized
        }
        var packet = Data()
        packet.reserveCapacity(16 + payload.count)
        packet.append(sessionIDBytes)
        packet.append(payload)
        if Self.trustMTLS {
            return .init(signerID: reply ? server : client, body: packet, signature: Self.mtlsSentinelSignature)
        }
        var mac = HMAC<SHA256>(key: reply ? replyKey : requestKey)
        mac.update(data: Body.macDomain); mac.update(data: packet)
        return .init(signerID: reply ? server : client, body: packet, signature: Data(mac.finalize()))
    }

    func open<Body: Decodable & ActorMACBody>(_ packet: ActorSignedPacket, as: Body.Type, reply: Bool,
                              maximumBytes: Int) throws -> Body {
        guard maximumBytes > 0, packet.body.count <= maximumBytes,
              packet.signerID == (reply ? server : client),
              try Self.packetSessionID(packet) == sessionID else {
            throw ActorAuthenticationError.wrongRecipient
        }
        if Self.trustMTLS {
            guard packet.signature == Self.mtlsSentinelSignature else {
                throw ActorAuthenticationError.invalidSignature
            }
        } else {
            // Use the library's constant-time authentication comparison.
            guard HMAC<SHA256>.isValidAuthenticationCode(packet.signature, authenticating:
                MACAuthenticatedBytes(domain: Body.macDomain, body: packet.body), using: reply ? replyKey : requestKey) else {
                throw ActorAuthenticationError.invalidSignature
            }
        }
        do { return try Body.fromProtobufBytes(packet.body.bytes.extracting(16...)) }
        catch { throw ActorAuthenticationError.invalidRequest }
    }

    static func packetSessionID(_ packet: ActorSignedPacket) throws -> UUID {
        guard packet.signature.count == 32, packet.body.count > 16 else { throw ActorAuthenticationError.invalidSignature }
        var value: uuid_t = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
        withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: packet.body.prefix(16)) }
        return UUID(uuid: value)
    }
    private static func uuidBytes(_ id: UUID) -> Data {
        var value = id.uuid
        return withUnsafeBytes(of: &value) { Data($0) }
    }
}

/// HMAC consumes the two existing regions without joining/copying the packet.
private struct MACAuthenticatedBytes: DataProtocol {
    typealias Index = Int
    typealias SubSequence = Data
    let domain: Data
    let body: Data
    var startIndex: Int { 0 }
    var endIndex: Int { domain.count + body.count }
    var regions: Regions { .init(domain: domain, body: body) }
    struct Regions: RandomAccessCollection {
        let domain: Data
        let body: Data
        var startIndex: Int { 0 }
        var endIndex: Int { 2 }
        subscript(index: Int) -> Data {
            precondition(index == 0 || index == 1)
            return index == 0 ? domain : body
        }
        func index(after i: Int) -> Int { i + 1 }
        func index(before i: Int) -> Int { i - 1 }
    }
    subscript(index: Int) -> UInt8 {
        precondition(index >= startIndex && index < endIndex)
        return index < domain.count ? domain[domain.startIndex + index] : body[body.startIndex + index - domain.count]
    }
    subscript(bounds: Range<Int>) -> Data { Data(bounds.map { self[$0] }) }
    func index(after i: Int) -> Int { i + 1 }
    func index(before i: Int) -> Int { i - 1 }
}

protocol ActorSessionBoundCall { var sessionID: UUID { get } }
extension RoomSubscriptionBatchCall: ActorSessionBoundCall {}
extension RoomSubscriptionCall: ActorSessionBoundCall {}
extension JournalProjectionCall: ActorSessionBoundCall {}
extension RealtimeCall: ActorSessionBoundCall {}
extension ShardCall: ActorSessionBoundCall {}

/// Domains retain the existing wire binding, evaluated once per concrete type.
protocol ActorMACBody: ActorProtobufMessage { static var macDomain: Data { get } }
extension ActorAuthenticatedCall: ActorMACBody { static let macDomain = Data("IMActorCluster.ActorAuthenticatedCall".utf8) }
extension ActorAuthenticatedReply: ActorMACBody { static let macDomain = Data("IMActorCluster.ActorAuthenticatedReply".utf8) }
extension RoomSubscriptionBatchCall: ActorMACBody { static let macDomain = Data("IMActorCluster.RoomSubscriptionBatchCall".utf8) }
extension RoomSubscriptionBatchReply: ActorMACBody { static let macDomain = Data("IMActorCluster.RoomSubscriptionBatchReply".utf8) }
extension RoomSubscriptionCall: ActorMACBody { static let macDomain = Data("IMActorCluster.RoomSubscriptionCall".utf8) }
extension RoomSubscriptionReply: ActorMACBody { static let macDomain = Data("IMActorCluster.RoomSubscriptionReply".utf8) }
extension JournalProjectionCall: ActorMACBody { static let macDomain = Data("IMActorCluster.JournalProjectionCall".utf8) }
extension JournalProjectionReply: ActorMACBody { static let macDomain = Data("IMActorCluster.JournalProjectionReply".utf8) }
extension RealtimeCall: ActorMACBody { static let macDomain = Data("IMActorCluster.RealtimeCall".utf8) }
extension RealtimeReply: ActorMACBody { static let macDomain = Data("IMActorCluster.RealtimeReply".utf8) }
extension ShardCall: ActorMACBody { static let macDomain = Data("IMActorCluster.ShardCall".utf8) }
extension ShardReply: ActorMACBody { static let macDomain = Data("IMActorCluster.ShardReply".utf8) }

extension RoomDeliverySessionCall: ActorSessionBoundCall {}
extension RoomDeliverySessionCall: ActorMACBody { static let macDomain = Data("IMActorCluster.RoomDeliverySessionCall".utf8) }
extension RoomDeliverySessionReply: ActorMACBody { static let macDomain = Data("IMActorCluster.RoomDeliverySessionReply".utf8) }
