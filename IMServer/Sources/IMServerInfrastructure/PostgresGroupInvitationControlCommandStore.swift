import IMServerContracts
import IMServerApplication
import FluentKit
import Foundation
import IMCore
import SQLKit

/// Opaque metadata only. No invitation bearer is stored in the control recovery journal.
package struct PostgresGroupInvitationControlCommandStore: Sendable {
    let database: any Database
    package func save(_ command: GroupInvitationOperationCommand) async throws {
        guard let sql = database as? any SQLDatabase else { throw GroupInvitationServiceError.corruptPersistenceState }
        let text = String(decoding:try ServerJSON.encode(command),as:UTF8.self)
        guard text.utf8.count <= 8_192 else { throw GroupInvitationServiceError.invalidRequest }
        try await sql.raw("INSERT INTO im.group_invitation_control_commands(actor_user_id,operation_id,command) VALUES (\(bind: try command.identity.accountID.requireUUID()),\(bind: try (command.identity.operation.rawOperationID).requireUUID()),\(bind: text)::jsonb) ON CONFLICT DO NOTHING").run()
        guard let stored = try await load(actor:try command.identity.accountID.requireUUID(),operation:try (command.identity.operation.rawOperationID).requireUUID()),stored == command else { throw GroupInvitationServiceError.conflict }
    }
    package func finishUncreatedDirectory(_ command: GroupInvitationOperationCommand, now: Date) async throws {
        guard case .create = command.intent.action, let sql = database as? any SQLDatabase else { throw GroupInvitationServiceError.corruptPersistenceState }
        try await sql.raw("UPDATE im.group_invite_creation_recovery SET state = 'completed',claim_token = NULL,lease_expires_at = NULL,last_error_code = NULL,completed_at = \(bind: now),updated_at = \(bind: now) WHERE actor_user_id = \(bind: try command.identity.accountID.requireUUID()) AND operation_id = \(bind: try (command.identity.operation.rawOperationID).requireUUID()) AND state <> 'completed'").run()
    }
    package func load(actor:UUID,operation:UUID) async throws -> GroupInvitationOperationCommand? {
        guard let sql = database as? any SQLDatabase else { throw GroupInvitationServiceError.corruptPersistenceState }
        guard let row = try await sql.raw("SELECT command::text AS value FROM im.group_invitation_control_commands WHERE actor_user_id = \(bind: actor) AND operation_id = \(bind: operation)").first(decoding:Text.self) else { return nil }
        return try ServerJSON.decode(GroupInvitationOperationCommand.self,from:Data(row.value.utf8))
    }
    private struct Text: Decodable { let value: String }
}
