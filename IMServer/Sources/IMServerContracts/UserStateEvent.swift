import Foundation
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf

/// 只属于用户同步流的持久事件类别；公共聊天内容必须使用房间日志。
public enum UserStateEventKind: String, Codable, CaseIterable, Sendable {
    case room
    case roomHead = "room_head"
    case membership
    case directRoomProfile = "direct_room_profile"
    case ownReadWatermark = "own_read_watermark"
    case directReadReceipt = "direct_read_receipt"
    case readReceiptPreferences = "read_receipt_preferences"
    case conversationState = "conversation_state"
    case contactAlias = "contact_alias"
    case timelineActivity = "timeline_activity"
    case directSendingCapability = "direct_sending_capability"
}

/// 与源操作原子提交的单个用户事件。源身份和目标用户构成稳定的重试身份。
public struct UserStateEvent: Equatable, Sendable {
    public let sourceEventID: EventID
    public let userID: UserID
    public let kind: UserStateEventKind
    public let payload: Data
    package let createdAtTimestamp: PersistenceTimestamp
    public var createdAt: Date { createdAtTimestamp.date }

    /// 在服务端可信边界校验二进制 `IMPersonalSyncPayload` 和持久化范围，不接受聊天正文类别。
    public init(sourceEventID: EventID, userID: UserID, kind: UserStateEventKind, payload: Data, createdAt: Date) throws {
        guard postgresTimestampCanEncode(createdAt) else { throw UserStateEventError.invalidEvent }
        try self.init(
            sourceEventID: sourceEventID,
            userID: userID,
            kind: kind,
            payload: payload,
            createdAt: PersistenceTimestamp(date: createdAt)
        )
    }

    public init(sourceEventID: EventID, userID: UserID, kind: UserStateEventKind, wirePayload: IMPersonalSyncPayload, createdAt: Date) throws {
        guard postgresTimestampCanEncode(createdAt) else { throw UserStateEventError.invalidEvent }
        try self.init(
            sourceEventID: sourceEventID,
            userID: userID,
            kind: kind,
            wirePayload: wirePayload,
            createdAt: PersistenceTimestamp(date: createdAt)
        )
    }

    /// 转发已提交的源事件时，保持数据库时间戳不变。
    package init(sourceEventID: EventID, userID: UserID, kind: UserStateEventKind, payload: Data,
                 createdAt: PersistenceTimestamp) throws {
        guard !payload.isEmpty, payload.count <= 256 * 1024,
              let wire = try? IMPersonalSyncPayload(serializedBytes: payload)
        else {
            throw UserStateEventError.invalidEvent
        }
        try self.init(sourceEventID: sourceEventID, userID: userID, kind: kind, wirePayload: wire, createdAt: createdAt)
    }

    package init(sourceEventID: EventID, userID: UserID, kind: UserStateEventKind, wirePayload: IMPersonalSyncPayload,
                 createdAt: PersistenceTimestamp) throws {
        guard wirePayload.projectionKind == kind.rawValue,
              postgresTimestampMicrosecondsCanEncode(createdAt.microseconds),
              let deterministic = try? wirePayload.serializedDeterministicData(),
              !deterministic.isEmpty,
              deterministic.count <= 256 * 1024
        else {
            throw UserStateEventError.invalidEvent
        }
        self.sourceEventID = sourceEventID
        self.userID = userID
        self.kind = kind
        self.payload = deterministic
        self.createdAtTimestamp = createdAt
    }

    public func decodedPayload() throws -> IMPersonalSyncPayload {
        guard let wire = try? IMPersonalSyncPayload(serializedBytes: payload),
              wire.projectionKind == kind.rawValue
        else {
            throw UserStateEventError.corruptPersistenceState
        }
        return wire
    }
}

public enum UserStateEventError: Error, Equatable, Sendable {
    case invalidEvent
    case identityConflict
    case corruptPersistenceState
}

/// 来源库的租约。目标提交成功而来源确认失败时，用原事件身份重新投影。
public struct UserStateEventLease: Sendable {
    public let event: UserStateEvent
    public let token: UUID
    public let attempt: Int
    public init(event: UserStateEvent, token: UUID, attempt: Int) {
        self.event = event
        self.token = token
        self.attempt = attempt
    }
}

public protocol UserStateEventOutbox: Sendable {
    func claim(now: Date, leaseDuration: TimeInterval, limit: Int) async throws -> [UserStateEventLease]
    func acknowledge(_ lease: UserStateEventLease, sequence: UInt64, now: Date) async throws -> Bool
    func retry(_ lease: UserStateEventLease, disposition: DurableRetryDisposition) async throws
}

/// 实现必须在当前用户归属的事务内完成去重、序号分配和用户日志追加。
public protocol UserStateEventProjecting: Sendable {
    func project(_ event: UserStateEvent) async throws -> UInt64
}
