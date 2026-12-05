import Foundation
import IMCore

/// 维护是仅供服务使用的房间轮次。重试时重新扫描持久化状态，
/// 不为每条请求虚构操作标识。
public enum RoomMaintenanceCommand: Codable, Equatable, Sendable {
    case trimLog(ActorRoomLogTrimWire)
    case purgeBookkeeping(ActorRoomBookkeepingPurgeWire)

    public var roomID: RoomID {
        switch self {
        case .trimLog(let value): value.roomID
        case .purgeBookkeeping(let value): value.roomID
        }
    }

    public var replayPolicy: RoomReplayPolicy { .noAutomaticRetry }
}

public enum ActorRoomLogRetentionModeWire: String, Codable, Equatable, Sendable {
    case window, permanent
}

public struct ActorRoomLogTrimWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let mode: ActorRoomLogRetentionModeWire
    public let windowSeconds: TimeInterval

    public init(roomID: RoomID, mode: ActorRoomLogRetentionModeWire,
                windowSeconds: TimeInterval) {
        self.roomID = roomID
        self.mode = mode
        self.windowSeconds = windowSeconds
    }
}

public struct ActorRoomBookkeepingPurgeWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let retentionSeconds: TimeInterval
    public let idempotencyRetentionSeconds: TimeInterval
    public let rowLimit: Int

    public init(roomID: RoomID, retentionSeconds: TimeInterval,
                idempotencyRetentionSeconds: TimeInterval, rowLimit: Int) {
        self.roomID = roomID
        self.retentionSeconds = retentionSeconds
        self.idempotencyRetentionSeconds = idempotencyRetentionSeconds
        self.rowLimit = rowLimit
    }
}

public enum RoomMaintenanceResult: Codable, Equatable, Sendable {
    case logTrimmed(ActorRoomLogTrimResultWire)
    case bookkeepingPurged(ActorRoomBookkeepingPurgeResultWire)
}

public struct ActorRoomLogTrimResultWire: Codable, Equatable, Sendable {
    public let advancedFloor: Bool
    public let deletedEvents: Int

    public init(advancedFloor: Bool, deletedEvents: Int) {
        self.advancedFloor = advancedFloor
        self.deletedEvents = deletedEvents
    }
}

public struct ActorRoomBookkeepingPurgeResultWire: Codable, Equatable, Sendable {
    public let deletedReviewJobs: Int
    public let deletedOperationRows: Int

    public init(deletedReviewJobs: Int, deletedOperationRows: Int) {
        self.deletedReviewJobs = deletedReviewJobs
        self.deletedOperationRows = deletedOperationRows
    }
}
