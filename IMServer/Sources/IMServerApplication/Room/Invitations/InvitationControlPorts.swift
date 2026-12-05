import Foundation
import IMCore

/// Durable command identity. A replay compares the stored command before any
/// new directory or quota work; completion only marks an uncreated directory.
package protocol GroupInvitationCommandJournal: Sendable {
    func save(_ command: GroupInvitationOperationCommand) async throws
    func load(actor: UUID, operation: UUID) async throws -> GroupInvitationOperationCommand?
    func finishUncreatedDirectory(_ command: GroupInvitationOperationCommand, now: Date) async throws
}

/// The quota authority owns the applicant lock, held generation and terminal
/// decision. A lease timeout alone never releases a reserved slot.
package protocol GroupJoinQuotaAuthority: Sendable {
    func reserve(_ request: GroupJoinSubmissionPersistenceRequest, roomID: RoomID,
                 inviteID: GroupInviteID, now: Date) async throws -> GroupJoinQuotaReservation
    @discardableResult
    func resolve(_ intent: GroupJoinQuotaIntent, outcome: GroupJoinQuotaOutcome,
                 targetRequestID: UUID?, now: Date) async throws -> Bool
    func releaseVerifiedDecision(_ receipt: GroupInvitationOperationReceipt,
                                 intent: GroupInvitationOperationIntent, now: Date) async throws
}
