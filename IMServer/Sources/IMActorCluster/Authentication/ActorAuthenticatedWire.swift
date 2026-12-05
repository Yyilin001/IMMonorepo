import Foundation
import IMActorContracts
import IMCore

public enum ActorServiceIDTag: IdentifierTag {}
public typealias ActorServiceID = Identifier<ActorServiceIDTag>

/// 权限来自本地信任映射；请求不能自行声明角色。
public enum ActorServicePermission: String, Codable, Hashable, Sendable {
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

public enum ActorCallPrincipal: Codable, Equatable, Sendable {
    case user(UserID)
    case service
}

/// 加密字节是下方封闭类型消息体的编码，而非按字符串分发的业务载荷。
/// 握手与发现使用 Ed25519；已协商会话使用 32 字节 HMAC 和会话前缀。
/// 接收方限制长度并认证原始字节后才解码，不重新编码业务消息体。
public struct ActorSignedPacket: Codable, Equatable, Sendable {
    public let signerID: ActorServiceID
    public let body: Data
    public let signature: Data

    public init(signerID: ActorServiceID, body: Data, signature: Data) {
        self.signerID = signerID
        self.body = body
        self.signature = signature
    }
}

public struct ActorSessionHello: Codable, Equatable, Sendable {
    // Version 4 requires a Core-issued execution window for all message writes.
    public static let protocolVersion = 4
    public let version: Int
    public let serviceID: ActorServiceID
    public let callerIncarnation: UUID
    public let recipient: ActorHostIdentity
    public let handshakeID: UUID
    public let agreementKey: Data?

    public init(version: Int = Self.protocolVersion, serviceID: ActorServiceID,
                callerIncarnation: UUID, recipient: ActorHostIdentity, handshakeID: UUID, agreementKey: Data? = nil) {
        self.version = version
        self.serviceID = serviceID
        self.callerIncarnation = callerIncarnation
        self.recipient = recipient
        self.handshakeID = handshakeID
        self.agreementKey = agreementKey
    }
}

public struct ActorSessionGrant: Codable, Equatable, Sendable {
    public let version: Int
    public let host: ActorHostIdentity
    public let serviceID: ActorServiceID
    public let callerIncarnation: UUID
    public let handshakeID: UUID
    public let sessionID: UUID
    public let remainingLifetime: ActorMilliseconds
    public var agreementKey: Data? = nil
}

public struct PolicyDirectoryPressure: Codable, Equatable, Sendable {
    public let closed: Bool
    public let owners: Int
    public let inFlight: Int
    public init(closed: Bool, owners: Int, inFlight: Int) {
        self.closed = closed; self.owners = owners; self.inFlight = inFlight
    }
}

public enum ActorRPCRequest: Codable, Equatable, Sendable {
    case sendWindow(demand: RoomSendCost, returned: RoomSendCost)
    case policyPressure(endpoint: String)
    case mutatePolicy(PolicyMutationWire)
    case policySnapshots(PolicySnapshotRequestWire)
    case updatePolicySnapshot(PolicySnapshotUpdateWire)
    case releasePolicyInterests(PolicyInterestReleaseWire)
    case forwardPair(ActorForwardPairWire)
    case roomCommand(RoomRequest)
    case messageBatch([RoomMessageBatchItem])
    case recoveryBatch([ActorRoomRecoveryItemQuery])
}

public enum ActorRPCResponse: Codable, Equatable, Sendable {
    case sendWindow(RoomSendCost)
    case result(RoomResponse)
    case messageBatch([RoomMessageBatchReplyItem])
    case recoveryBatch([CoreRoomQueryReply])
    case acknowledged
    case policyMutationIdentityConflict(PolicyMutationWire)
    case policyPressure(PolicyDirectoryPressure)
    case policyMutationCommitted(PolicyMutationReceiptWire)
    case policySnapshots(PolicySnapshotBatchWire)
    case forwardPair(ActorForwardMessageResultWire)
    case failure(RoomCallFailure)
}

public struct RoomMessageBatchItem: Codable, Equatable, Sendable {
    static let maximumCount = 32
    static let maximumRequestBytes = 65_536
    static let maximumReplyBytes = 262_144

    let operation: MessageSendOperationCommand

    var request: RoomRequest { .messaging(.sendOperation(operation)) }

    static func allows(_ operation: MessageSendOperationCommand) -> Bool {
        let command = operation.command
        return command.text.utf8.count <= 512 && command.media.isEmpty && command.mentions.isEmpty
            && command.entities.isEmpty && command.replyTo == nil && command.forwardedFrom == nil
    }
}

public enum RoomMessageBatchOutcome: Codable, Equatable, Sendable {
    case result(RoomResponse)
    case failure(RoomCallFailure)
}

public struct RoomMessageBatchReplyItem: Codable, Equatable, Sendable {
    let index: Int
    let outcome: RoomMessageBatchOutcome
}

public struct ActorAuthenticatedCall: Codable, Equatable, Sendable {
    public let version: Int
    public let serviceID: ActorServiceID
    public let callerIncarnation: UUID
    public let recipient: ActorHostIdentity
    public let sessionID: UUID
    public let sequence: UInt64
    public let attemptID: UUID
    public let traceID: UUID
    public let remainingBudget: ActorMilliseconds
    public let principal: ActorCallPrincipal
    public let sendClaim: RoomSendClaim?
    public let request: ActorRPCRequest

    public init(version: Int = ActorSessionHello.protocolVersion,
                serviceID: ActorServiceID, callerIncarnation: UUID, recipient: ActorHostIdentity,
                sessionID: UUID, sequence: UInt64, attemptID: UUID, traceID: UUID,
                remainingBudget: ActorMilliseconds, principal: ActorCallPrincipal,
                sendClaim: RoomSendClaim? = nil, request: ActorRPCRequest) {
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

public struct ActorAuthenticatedReply: Codable, Equatable, Sendable {
    public let version: Int
    public let host: ActorHostIdentity
    public let sessionID: UUID
    public let sequence: UInt64
    public let attemptID: UUID
    public let response: ActorRPCResponse

    init(version: Int, host: ActorHostIdentity, sessionID: UUID, sequence: UInt64,
         attemptID: UUID, response: ActorRPCResponse) {
        self.version = version
        self.host = host
        self.sessionID = sessionID
        self.sequence = sequence
        self.attemptID = attemptID
        self.response = response
    }

    public init(call: ActorAuthenticatedCall, response: ActorRPCResponse) {
        self.version = ActorSessionHello.protocolVersion
        self.host = call.recipient
        self.sessionID = call.sessionID
        self.sequence = call.sequence
        self.attemptID = call.attemptID
        self.response = response
    }
}

public enum ActorAuthenticationError: Error, Equatable, Codable, Sendable {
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
