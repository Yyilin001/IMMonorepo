import Foundation
import IMCore

/// 房间消息操作携带身份，不携带服务器生成的事件 ID 或时钟。
public enum ActorMentionTargetWire: Codable, Equatable, Sendable {
    case user(UserID)
    case everyone
}

public enum ActorMessagingOperationID: Codable, Equatable, Sendable {
    case send(ClientMessageID)
    case edit(MessageEditOperationID)
    case withdraw(MessageWithdrawalOperationID)
    case mutation(OperationReference)
}

/// D1 房间范围命令族的判别字段。
public enum RoomMessagingCommand: Codable, Equatable, Sendable {
    case sendOperation(MessageSendOperationCommand)
    case recoverSendOperation(MessageSendOperationRecoveryRequest)
    case editOperation(MessageEditOperationCommand)
    case withdrawOperation(MessageWithdrawalOperationCommand)
    case recoverMutation(MessageMutationRecoveryRequest)

    public var roomID: RoomID {
        switch self {
        case .sendOperation(let value): value.command.roomID
        case .recoverSendOperation(let value): if case .room(let room)=value.identity.scope { room } else { preconditionFailure("validated send scope") }
        case .editOperation(let value): value.roomID
        case .withdrawOperation(let value): value.roomID
        case .recoverMutation(let value): if case .message(let room,_) = value.identity.scope { room } else { preconditionFailure("validated mutation scope") }
        }
    }
    public var actorUserID: UserID {
        switch self {
        case .sendOperation(let value): value.command.senderUserID
        case .recoverSendOperation(let value): value.identity.accountID
        case .editOperation(let value): value.actorUserID
        case .withdrawOperation(let value): value.actorUserID
        case .recoverMutation(let value): value.identity.accountID
        }
    }
    public var operationID: ActorMessagingOperationID {
        switch self {
        case .sendOperation(let value): .send(value.command.clientMessageID)
        case .recoverSendOperation(let value): .mutation(value.identity.operation)
        case .editOperation(let value): .edit(value.operationID)
        case .withdrawOperation(let value): .withdraw(value.operationID)
        case .recoverMutation(let value): .mutation(value.identity.operation)
        }
    }
    /// 四种操作都具有持久化、限定范围的幂等身份。
    public var retryPolicy: RoomReplayPolicy { .durableIdempotent }
}
