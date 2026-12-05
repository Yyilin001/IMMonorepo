import Foundation
import IMCore

public enum ActorRoomReceiptWireError: Error, Equatable, Sendable {
    case invalidRequest
    case invalidResult
}

public struct ActorRecordReadReceiptWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public let operationID: ReadReceiptOperationID
    public let readThroughRoomSequence: UInt64

    public init(roomID: RoomID, actorUserID: UserID, operationID: ReadReceiptOperationID,
                readThroughRoomSequence: UInt64) throws {
        _ = try RecordReadReceiptCommand(roomID: roomID, actorUserID: actorUserID,
                                            operationID: operationID,
                                            readThroughRoomSequence: readThroughRoomSequence)
        self.roomID = roomID; self.actorUserID = actorUserID
        self.operationID = operationID; self.readThroughRoomSequence = readThroughRoomSequence
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(roomID: values.decode(RoomID.self, forKey: .roomID),
                      actorUserID: values.decode(UserID.self, forKey: .actorUserID),
                      operationID: values.decode(ReadReceiptOperationID.self, forKey: .operationID),
                      readThroughRoomSequence: values.decode(UInt64.self, forKey: .readThroughRoomSequence))
    }

    private enum CodingKeys: String, CodingKey {
        case roomID, actorUserID, operationID, readThroughRoomSequence
    }
}

public struct ActorReadReceiptWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let userID: UserID
    public let readThroughRoomSequence: UInt64
    public let recordedAt: Date
    public init(roomID: RoomID, userID: UserID, readThroughRoomSequence: UInt64,
                recordedAt: Date) {
        self.roomID = roomID; self.userID = userID
        self.readThroughRoomSequence = readThroughRoomSequence; self.recordedAt = recordedAt
    }
}

public enum ActorRecordReadReceiptResultWire: Codable, Equatable, Sendable {
    case recorded(ActorReadReceiptWire)
    case idempotent(ActorReadReceiptWire)
    case idempotencyConflict
}

public struct ActorReadReceiptReadersQueryWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let messageID: MessageID
    public let actorUserID: UserID
    public let cursor: String?
    public let pageSize: Int

    public init(roomID: RoomID, messageID: MessageID, actorUserID: UserID,
                cursor: String?, pageSize: Int) throws {
        guard (1...100).contains(pageSize) else { throw ActorRoomReceiptWireError.invalidRequest }
        self.roomID = roomID; self.messageID = messageID
        self.actorUserID = actorUserID; self.cursor = cursor; self.pageSize = pageSize
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(roomID: values.decode(RoomID.self, forKey: .roomID),
                      messageID: values.decode(MessageID.self, forKey: .messageID),
                      actorUserID: values.decode(UserID.self, forKey: .actorUserID),
                      cursor: values.decodeIfPresent(String.self, forKey: .cursor),
                      pageSize: values.decode(Int.self, forKey: .pageSize))
    }
    private enum CodingKeys: String, CodingKey { case roomID, messageID, actorUserID, cursor, pageSize }
}

public struct ActorReadReceiptReaderWire: Codable, Equatable, Sendable {
    public let userID: UserID
    public init(userID: UserID) { self.userID = userID }
}

public struct ActorReadReceiptReadersPageWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let messageID: MessageID
    public let readers: [ActorReadReceiptReaderWire]
    public let nextCursor: String?
    public init(roomID: RoomID, messageID: MessageID,
                readers: [ActorReadReceiptReaderWire], nextCursor: String?) {
        self.roomID = roomID; self.messageID = messageID
        self.readers = readers; self.nextCursor = nextCursor
    }
}

public enum RoomReceiptCommand: Codable, Equatable, Sendable {
    case record(ActorRecordReadReceiptWire)
    public var roomID: RoomID {
        switch self { case .record(let value): value.roomID }
    }
    public var actorUserID: UserID {
        switch self { case .record(let value): value.actorUserID }
    }
    public var operationID: ReadReceiptOperationID {
        switch self { case .record(let value): value.operationID }
    }
    public var replayPolicy: RoomReplayPolicy { .durableIdempotent }
}

public enum RoomReceiptQuery: Codable, Equatable, Sendable {
    /// 房间本地的读者候选项。所有者绝不返回最终读者页面；
    /// 候选项必须经过权威控制侧隐私过滤。
    case readerCandidates(ActorReadReceiptReadersQueryWire)
    case recover(ReadReceiptRecoveryRequest)
    public var roomID: RoomID {
        switch self { case .readerCandidates(let value): value.roomID; case .recover(let value):value.command.roomID }
    }
    public var actorUserID: UserID {
        switch self { case .readerCandidates(let value): value.actorUserID; case .recover(let value):value.command.actorUserID }
    }
    public var replayPolicy: RoomReplayPolicy { .readOnly }
}

public enum ActorRoomReceiptFailureWire: Codable, Equatable, Sendable {
    case store(ActorReadReceiptStoreErrorWire)
    case serverBusy
}

public enum RoomReceiptResult: Codable, Equatable, Sendable {
    case recordFailure(ActorRoomReceiptFailureWire)
    case readersFailure(ActorReadReceiptStoreErrorWire)
    case record(ActorRecordReadReceiptResultWire)
    case recovery(ReadReceiptRecoveryResult)
    case readers(ActorReadReceiptReadersPageWire)
    case readerCandidates(ActorReadReceiptCandidatePageWire)
}

/// 可选的物理微批传输为每项保留结果或领域拒绝。
/// 这不表示房间 Actor 会顺序遍历这些请求。
public struct ActorReadReceiptRecordBatchWire: Codable, Equatable, Sendable {
    public let requests: [ActorRecordReadReceiptWire]
    public init(requests: [ActorRecordReadReceiptWire]) throws {
        guard (1...128).contains(requests.count) else { throw ActorRoomReceiptWireError.invalidRequest }
        self.requests = requests
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(requests: values.decode([ActorRecordReadReceiptWire].self, forKey: .requests))
    }
    private enum CodingKeys: String, CodingKey { case requests }
}

public enum ActorReadReceiptStoreErrorWire: String, Codable, Equatable, Sendable {
    case ownerChanged, roomNotFound, messageNotFound, actorNotMember
    case roomSequenceNotFound, invalidRequest, corruptPersistenceState
}

public enum ActorReadReceiptBatchItemResultWire: Codable, Equatable, Sendable {
    case success(ActorRecordReadReceiptResultWire)
    case failure(ActorReadReceiptStoreErrorWire)
}

public struct ActorReadReceiptRecordBatchResultWire: Codable, Equatable, Sendable {
    public let results: [ActorReadReceiptBatchItemResultWire]
    public init(results: [ActorReadReceiptBatchItemResultWire]) { self.results = results }
}

/// 只包含房间所有者负责的事实。组装面向调用方的读者页面前，
/// 须在控制数据库中检查候选身份是否可披露。
public struct ActorReadReceiptCandidateWire: Codable, Equatable, Sendable {
    public let userID: UserID
    public let readThroughRoomSequence: UInt64
    public init(userID: UserID, readThroughRoomSequence: UInt64) {
        self.userID = userID
        self.readThroughRoomSequence = readThroughRoomSequence
    }
}

public struct ActorReadReceiptCandidatePageWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let messageID: MessageID
    public let candidates: [ActorReadReceiptCandidateWire]
    public let nextCursor: String?
    public init(roomID: RoomID, messageID: MessageID,
                candidates: [ActorReadReceiptCandidateWire], nextCursor: String?) {
        self.roomID = roomID
        self.messageID = messageID
        self.candidates = candidates
        self.nextCursor = nextCursor
    }
}
