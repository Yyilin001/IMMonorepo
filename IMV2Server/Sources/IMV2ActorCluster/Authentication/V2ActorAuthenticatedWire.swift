import Foundation
import IMActorSystem
import IMV2ActorContracts
import IMV2Core

public enum V2ActorServiceIDTag: V2IdentifierTag {}
public typealias V2ActorServiceID = V2Identifier<V2ActorServiceIDTag>

/// 权限来自本地信任映射；请求不能自行声明角色。
public enum V2ActorServicePermission: String, Codable, Hashable, Sendable {
    case roomMaintenance
    case userRoomCalls
    case trustedSafety
    case specialAccountAudit
    case roomCoordination
    /// Dedicated deployment authority, separate from room Hosts and callers.
    case realtimePublish
    case realtimeReceive
    case policyMutation
    case policyRegistration
}

public enum V2ActorCallPrincipal: Codable, Equatable, Sendable {
    case user(UserID)
    case service
}

/// 加密字节是下方封闭类型消息体的编码，而非按字符串分发的业务载荷。
/// 握手与发现使用 Ed25519；已协商会话使用 32 字节 HMAC 和会话前缀。
/// 接收方限制长度并认证原始字节后才解码，不重新编码业务消息体。
public struct V2ActorSignedPacket: Codable, Equatable, Sendable {
    public let signerID: V2ActorServiceID
    public let body: Data
    public let signature: Data

    public init(signerID: V2ActorServiceID, body: Data, signature: Data) {
        self.signerID = signerID
        self.body = body
        self.signature = signature
    }
}

public struct V2ActorSessionHello: Codable, Equatable, Sendable {
    // Version 4 requires a Core-issued execution window for all message writes.
    public static let protocolVersion = 4
    public let version: Int
    public let serviceID: V2ActorServiceID
    public let callerIncarnation: UUID
    public let recipient: V2ActorHostIdentity
    public let handshakeID: UUID
    public let agreementKey: Data?

    public init(version: Int = Self.protocolVersion, serviceID: V2ActorServiceID,
                callerIncarnation: UUID, recipient: V2ActorHostIdentity, handshakeID: UUID, agreementKey: Data? = nil) {
        self.version = version
        self.serviceID = serviceID
        self.callerIncarnation = callerIncarnation
        self.recipient = recipient
        self.handshakeID = handshakeID
        self.agreementKey = agreementKey
    }
}

public struct V2ActorSessionGrant: Codable, Equatable, Sendable {
    public let version: Int
    public let host: V2ActorHostIdentity
    public let serviceID: V2ActorServiceID
    public let callerIncarnation: UUID
    public let handshakeID: UUID
    public let sessionID: UUID
    public let remainingLifetime: V2ActorMilliseconds
    public var agreementKey: Data? = nil
    /// Hard ceiling for a single claim. This signed limit is not spendable credit.
    var maximumSendClaim = V2RoomSendCost.zero
}

public struct V2PolicyDirectoryPressure: Codable, Equatable, Sendable {
    public let closed: Bool
    public let owners: Int
    public let inFlight: Int
    public init(closed: Bool, owners: Int, inFlight: Int) {
        self.closed = closed; self.owners = owners; self.inFlight = inFlight
    }
}

public enum V2ActorRPCRequest: Codable, Equatable, Sendable {
    case sendWindow(demand: V2RoomSendCost, returned: V2RoomSendCost)
    case policyPressure(endpoint: String)
    case mutatePolicy(V2PolicyMutationWire)
    case policySnapshots(V2PolicySnapshotRequestWire)
    case updatePolicySnapshot(V2PolicySnapshotUpdateWire)
    case releasePolicyInterests(V2PolicyInterestReleaseWire)
    case forwardPair(V2ActorForwardPairWire)
    case roomCommand(V2RoomRequest)
    case messageBatch([V2RoomMessageBatchItem])
    case recoveryBatch([V2ActorRoomRecoveryItemQuery])
}

public enum V2ActorRPCResponse: Codable, Equatable, Sendable {
    case sendWindow(V2RoomSendCost)
    case result(V2RoomResponse)
    case messageBatch([V2RoomMessageBatchReplyItem])
    case recoveryBatch([V2CoreRoomQueryReply])
    case acknowledged
    case policyMutationIdentityConflict(V2PolicyMutationWire)
    case policyPressure(V2PolicyDirectoryPressure)
    case policyMutationCommitted(V2PolicyMutationReceiptWire)
    case policySnapshots(V2PolicySnapshotBatchWire)
    case forwardPair(V2ActorForwardMessageResultWire)
    case failure(V2RoomCallFailure)
}

public struct V2RoomMessageBatchItem: Codable, Equatable, Sendable {
    static let maximumCount = IMReplyParts.maximumCount
    static let maximumPlainTextBytes = 512
    static let maximumRequestBytes = 65_536
    static let maximumReplyBytes = 262_144

    let operation: V2MessageSendOperationCommand

    var request: V2RoomRequest { .messaging(.sendOperation(operation)) }

    static func allows(_ operation: V2MessageSendOperationCommand) -> Bool {
        let command = operation.command
        return command.text.utf8.count <= maximumPlainTextBytes && command.media.isEmpty && command.mentions.isEmpty
            && command.entities.isEmpty && command.replyTo == nil && command.forwardedFrom == nil
    }
}

public enum V2RoomMessageBatchOutcome: Codable, Equatable, Sendable {
    case result(V2RoomResponse)
    case failure(V2RoomCallFailure)
}

public struct V2RoomMessageBatchReplyItem: Codable, Equatable, Sendable {
    let index: Int
    let outcome: V2RoomMessageBatchOutcome
}

public struct V2ActorAuthenticatedCall: Codable, Equatable, Sendable {
    public let version: Int
    public let serviceID: V2ActorServiceID
    public let callerIncarnation: UUID
    public let recipient: V2ActorHostIdentity
    public let sessionID: UUID
    public let sequence: UInt64
    public let attemptID: UUID
    public let traceID: UUID
    public let remainingBudget: V2ActorMilliseconds
    public let principal: V2ActorCallPrincipal
    public let sendClaim: V2RoomSendClaim?
    public let request: V2ActorRPCRequest

    public init(version: Int = V2ActorSessionHello.protocolVersion,
                serviceID: V2ActorServiceID, callerIncarnation: UUID, recipient: V2ActorHostIdentity,
                sessionID: UUID, sequence: UInt64, attemptID: UUID, traceID: UUID,
                remainingBudget: V2ActorMilliseconds, principal: V2ActorCallPrincipal,
                sendClaim: V2RoomSendClaim? = nil, request: V2ActorRPCRequest) {
        self.sendClaim = sendClaim
        self.version = version
        self.serviceID = serviceID
        self.callerIncarnation = callerIncarnation
        self.recipient = recipient
        self.sessionID = sessionID
        self.sequence = sequence
        self.attemptID = attemptID
        self.traceID = traceID
        self.remainingBudget = remainingBudget
        self.principal = principal
        self.request = request
    }
}

public struct V2ActorAuthenticatedReply: Codable, Equatable, Sendable {
    public let version: Int
    public let host: V2ActorHostIdentity
    public let sessionID: UUID
    public let sequence: UInt64
    public let attemptID: UUID
    public let response: V2ActorRPCResponse

    init(version: Int, host: V2ActorHostIdentity, sessionID: UUID, sequence: UInt64,
         attemptID: UUID, response: V2ActorRPCResponse) {
        self.version = version
        self.host = host
        self.sessionID = sessionID
        self.sequence = sequence
        self.attemptID = attemptID
        self.response = response
    }

    public init(call: V2ActorAuthenticatedCall, response: V2ActorRPCResponse) {
        self.version = V2ActorSessionHello.protocolVersion
        self.host = call.recipient
        self.sessionID = call.sessionID
        self.sequence = call.sequence
        self.attemptID = call.attemptID
        self.response = response
    }
}

public enum V2ActorAuthenticationError: Error, Equatable, Codable, Sendable {
    case invalidConfiguration
    case oversized
    case invalidSignature
    case unknownService
    case invalidRequest
    case unsupportedVersion
    case wrongRecipient
    case forbidden
    case sessionExpired
    case replay
    case overloaded
}
