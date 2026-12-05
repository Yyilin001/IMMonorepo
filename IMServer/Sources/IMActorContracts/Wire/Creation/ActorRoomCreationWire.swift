import Foundation
import IMCore

public enum ActorRoomCreationResult: Codable, Equatable, Sendable {
    case provenDirect(DirectRoomOperationResult)
    case provenGroup(GroupCreationOperationResult)
}

/// 控制域发往所有者的内部引导身份；不得将其作为未经认证的网关命令接受。
public struct ActorGroupCreationIntentWire: Codable, Equatable, Sendable {
    public let actorUserID: UserID
    public let operationID: GroupRoomOperationID
    public let roomID: RoomID
    public let eventID: EventID
    public let roomShardID: String
    public let routeEpoch: Int64
    public let requestFingerprint: Data
    public let audienceMemberCount: Int
    public let state: ActorGroupCreationIntentStateWire
    public init(actorUserID: UserID, operationID: GroupRoomOperationID, roomID: RoomID, eventID: EventID, roomShardID: String, routeEpoch: Int64, requestFingerprint: Data, audienceMemberCount: Int, state: ActorGroupCreationIntentStateWire) {
        self.actorUserID = actorUserID; self.operationID = operationID; self.roomID = roomID; self.eventID = eventID
        self.roomShardID = roomShardID; self.routeEpoch = routeEpoch; self.requestFingerprint = requestFingerprint
        self.audienceMemberCount = audienceMemberCount; self.state = state
    }
}
public enum ActorGroupCreationIntentStateWire: String, Codable, Equatable, Sendable { case prepared, committed }

public struct ActorGroupCreationManifestPageWire: Codable, Equatable, Sendable {
    public let pageNumber: Int
    public let memberUserIDs: [UserID]
    public let isFinal: Bool
    public let digest: Data
    public init(pageNumber: Int, memberUserIDs: [UserID], isFinal: Bool, digest: Data) {
        self.pageNumber = pageNumber; self.memberUserIDs = memberUserIDs; self.isFinal = isFinal; self.digest = digest
    }
}
public enum ActorRoomBootstrapCommand: Codable, Equatable, Sendable {
    case provenDirect(ProvenDirectBootstrap)
    case provenDirectRecovery(ProvenDirectRecovery)
    case provenGroup(ProvenGroupBootstrap)
    public var roomID: RoomID {
        switch self {
        case .provenDirect(let v): v.roomID
        case .provenDirectRecovery(let v): v.roomID
        case .provenGroup(let v): v.placement.roomID
        }
    }
    public var retryPolicy: RoomReplayPolicy { .durableIdempotent }
}

/// 已固定的待处理受众，包括控制关系是否已实体化。
