import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// The Store owns each transaction and its post-commit work. These phases
/// borrow its connection and retain the inbox, operation, then room lock order.
struct RoomWriteForwardInboxPath: Sendable {
    let activationScope: RoomActivationWriteScope?

    /// The Store owns authorization receipt checks and scalar acceptance. Both
    /// callbacks execute on this same borrowed transaction connection.
    struct AcceptanceOperations: Sendable {
        let acquireOperationLock: @Sendable (UUID, UUID, UUID, any SQLDatabase) async throws -> Void
        let validateCommand: @Sendable (SendMessageCommand) throws -> Void
        let acceptMessage: @Sendable (SendMessageCommand, ForwardInboxAuthorization, any Database) async throws -> RoomWriteCommit
    }

    func preflight(
        export: ForwardExport,
        transaction: any Database
    ) async throws -> (SendMessageCommand?, ForwardImportOutcome?, RoomWriteCommit?) {
        guard let sql = transaction as? any SQLDatabase else { throw ForwardInboxError.corruptPersistenceState }
        let row = try await lockForwardInbox(exportID: export.intent.exportID, sql: sql)
        try await activationScope?.require([export.intent.targetRoomID], sql: sql)
        guard row.digest == export.digest else { throw ForwardInboxError.idempotencyConflict }
        if row.state == "completed" || row.state == "rejected" { return (nil, try row.outcome, nil) }
        guard row.payload == export.payload else { throw ForwardInboxError.idempotencyConflict }
        guard let authority = try await forwardInboxAuthorization(row, sql: sql) else {
            guard row.state == "pending" else { throw ForwardInboxError.corruptPersistenceState }
            return (nil, .pending(.media), nil)
        }
        // 限制值不参与命令身份。接受事务中应用当前限制，
        // 保持持久化 INVALID_ARGUMENT 拒绝和已接受回执恢复语义。
        let identityLimits = try MessageCommandLimits(maxUTF8Bytes: max(export.intent.text.utf8.count, 1))
        let command = try authority.command(limits: identityLimits)
        if row.state == "accepted" {
            guard let completion = try await sql.raw("""
                SELECT message_id,room_id,room_sequence,timeline_sequence,
                    sender_user_id,client_message_id,fingerprint_version,request_fingerprint,created_at,
                    event_id AS source_event_id,accepted_membership_revision,direct_recipient_user_id,
                    group_capacity_class
                FROM im.message_send_completions WHERE room_id=\(bind: export.intent.targetRoomID)
                    AND sender_user_id=\(bind: export.intent.actorUserID)
                    AND client_message_id=\(bind: export.intent.targetClientMessageID)
                """).first(decoding: MessageOperationReplayRow.self),
                case .accepted(let receipt, let fingerprint) = try completion.operation(),
                fingerprint == command.fingerprint, receipt.messageID.uuidValue == row.messageID,
                Int64(exactly: receipt.roomSequence) == row.roomSequence,
                postgresTimestampCanEncode(receipt.createdAt) else {
                throw ForwardInboxError.corruptPersistenceState
            }
            return (command, nil, .init(outcome: .idempotent(receipt)))
        }
        return (command, nil, nil)
    }

    func accept(
        export: ForwardExport,
        limits: MessageCommandLimits,
        now: Date,
        transaction: any Database,
        operations: AcceptanceOperations
    ) async throws -> (
        outcome: ForwardImportOutcome,
        command: SendMessageCommand?,
        commit: RoomWriteCommit?
    ) {
        guard let sql = transaction as? any SQLDatabase else { throw ForwardInboxError.corruptPersistenceState }
        let row = try await lockForwardInbox(exportID: export.intent.exportID, sql: sql)
        guard row.digest == export.digest else { throw ForwardInboxError.idempotencyConflict }
        if row.state == "completed" || row.state == "rejected" {
            try await activationScope?.require([export.intent.targetRoomID], sql: sql)
            return (try row.outcome, nil, nil)
        }
        guard row.payload == export.payload else { throw ForwardInboxError.idempotencyConflict }
        guard let authority = try await forwardInboxAuthorization(row, sql: sql) else {
            guard row.state == "pending" else { throw ForwardInboxError.corruptPersistenceState }
            try await activationScope?.require([export.intent.targetRoomID], sql: sql)
            return (.pending(.media), nil, nil)
        }
        // 保持收件箱 -> 消息操作 -> 房间锁的顺序。
        // 命令校验可能持久化拒绝结果，因此此前须先设置围栏；
        // 上方的回执与待处理读取也分别在返回前经过围栏检查。
        try await operations.acquireOperationLock(export.intent.targetRoomID,
            export.intent.actorUserID, export.intent.targetClientMessageID, sql)
        try await assertForwardInboxOwner(authority, sql: sql)
        try await activationScope?.require([export.intent.targetRoomID], sql: sql)
        guard postgresTimestampCanEncode(now) else { throw ForwardInboxError.corruptPersistenceState }
        do {
            // 后续部署采用更小的文本上限时，
            // 不能使已提交回执的恢复结果失效。
            let replayLimits = row.state == "accepted"
                ? try MessageCommandLimits(maxUTF8Bytes: max(export.intent.text.utf8.count, 1)) : limits
            let command = try authority.command(limits: replayLimits)
            try operations.validateCommand(command)
            let commit = try await operations.acceptMessage(command, authority, transaction)
            switch commit.outcome {
            case .accepted, .idempotent:
                guard let receipt = commit.outcome.acceptanceReceipt else { throw ForwardInboxError.corruptPersistenceState }
                try await recordForwardInboxAcceptance(row, receipt: receipt, now: now, sql: sql)
                return (.pending(.finalization), command, commit)
            case .denied:
                return (try await rejectForwardInbox(row, code: "DIRECT_MESSAGE_RESTRICTED", now: now, sql: sql), nil, nil)
            case .idempotencyConflict:
                return (try await rejectForwardInbox(row, code: "IDEMPOTENCY_CONFLICT", now: now, sql: sql), nil, nil)
            case .rateLimited, .unavailable:
                return (.pending(.admission), nil, nil)
            }
        } catch SendOperationResponseError.directPolicyDenied {
            return (try await rejectForwardInbox(row, code: "DIRECT_MESSAGE_RESTRICTED", now: now, sql: sql), nil, nil)
        } catch RoomWriteStoreError.actorNotEligible {
            return (try await rejectForwardInbox(row, code: "FORBIDDEN", now: now, sql: sql), nil, nil)
        } catch RoomWriteStoreError.actorMuted {
            return (try await rejectForwardInbox(row, code: "ACTOR_MUTED", now: now, sql: sql), nil, nil)
        } catch RoomWriteStoreError.roomFrozen {
            return (try await rejectForwardInbox(row, code: "ROOM_FROZEN", now: now, sql: sql), nil, nil)
        } catch SendMessageValidationError.invalidTextLength {
            return (try await rejectForwardInbox(row, code: "INVALID_ARGUMENT", now: now, sql: sql), nil, nil)
        }
    }

    func complete(
        export: ForwardExport,
        commit: RoomWriteCommit,
        now: Date,
        transaction: any Database
    ) async throws -> ForwardImportOutcome {
        guard let sql = transaction as? any SQLDatabase else { throw ForwardInboxError.corruptPersistenceState }
        let row = try await lockForwardInbox(exportID: export.intent.exportID, sql: sql)
        try await activationScope?.require([export.intent.targetRoomID], sql: sql)
        if row.state == "completed" { return try row.outcome }
        try await assertForwardInboxOwner(.init(export: try row.export, mediaIDs: []), sql: sql)
        guard row.state == "accepted", let receipt = commit.outcome.acceptanceReceipt,
              row.messageID == receipt.messageID.uuidValue,
              row.roomSequence == Int64(exactly: receipt.roomSequence)
        else { throw ForwardInboxError.corruptPersistenceState }
        try await sql.raw("""
            UPDATE im.message_forward_inbox SET state = 'completed', completed_at = \(bind: now)
            WHERE export_id = \(bind: row.exportID) AND state = 'accepted'
            """).run()
        return .accepted(messageID: receipt.messageID, roomSequence: receipt.roomSequence)
    }
}
