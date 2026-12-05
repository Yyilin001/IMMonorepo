import IMActorContracts
import IMServerContracts
import Foundation
import IMCore
import SQLKit

/// Immutable input for the scalar read after the operation, owner and
/// activation locks have been acquired on this borrowed transaction.
struct ScalarAcceptanceContext {
    let command: SendMessageCommand
    let roomID: UUID
    let senderID: UUID
    let clientMessageID: UUID
    let capacityProfileID: String
    let now: Date
    let cachedDirectPolicy: DirectSendPolicyCache.Entry?
    let importedForward: ForwardInboxAuthorization?
    let controlScopeRoomKinds: [UUID: String]?
    var leasedPolicy: DirectSendControlPolicy? = nil
    var leasedAccount: PolicyAccountFacts? = nil
}

enum ScalarAcceptancePreparation {
    case replay(RoomWriteCommit)
    case fresh(Fresh)

    struct Fresh {
        let loaded: MessageAcceptanceContextRow
        let room: RoomRow
        let usesDirectRoomLog: Bool
    }
}

struct ScalarAuthorizedAdmission {
    let actorRole: String?
    let senderIsActive: Bool?
    let muted: Bool?

}

/// Runs only on the connection borrowed from RoomWriteTransactionCoordinator.
/// It neither starts a transaction nor publishes post-commit state.
enum RoomWriteScalarPath {
    static func prepare(_ context: ScalarAcceptanceContext,
                        sql: any SQLDatabase) async throws -> ScalarAcceptancePreparation {
        let loaded = try await ScalarMessagePreflight.load(
            roomID: context.roomID, senderID: context.senderID,
            clientMessageID: context.clientMessageID, now: context.now,
            cachedDirectPolicy: context.cachedDirectPolicy, leasedPolicy: context.leasedPolicy, leasedAccount: context.leasedAccount, sql: sql)
        let room = loaded.room
        guard context.controlScopeRoomKinds == nil
                || context.controlScopeRoomKinds?[context.roomID] == room.kind else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        // The forward inbox remains live until its terminal marker is written.
        if let importedForward = context.importedForward {
            try await assertForwardInboxOwner(importedForward, sql: sql)
        }
        // A completed operation replays before current membership or capacity
        // checks. Its original identity and fingerprint remain authoritative.
        switch try loaded.existingOperation() {
        case .accepted(let receipt, let fingerprint):
            if fingerprint == context.command.fingerprint,
               !postgresTimestampCanEncode(receipt.createdAt) {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            return .replay(.init(outcome: fingerprint == context.command.fingerprint
                ? .idempotent(receipt) : .idempotencyConflict))
        case nil:
            break
        }
        guard room.capacityProfileID == context.capacityProfileID else {
            throw RoomWriteStoreError.capacityProfileMismatch
        }
        guard room.frozenAt == nil else { throw RoomWriteStoreError.roomFrozen }
        return .fresh(.init(loaded: loaded, room: room,
                            usesDirectRoomLog: room.kind == "direct"))
    }

    static func admission(_ fresh: ScalarAcceptancePreparation.Fresh) throws -> ScalarAuthorizedAdmission {
        .init(actorRole: fresh.loaded.actorRole, senderIsActive: fresh.loaded.senderIsActive, muted: fresh.loaded.muted)
    }

    static func authorizeContent(_ fresh: ScalarAcceptancePreparation.Fresh,
                                 admission: ScalarAuthorizedAdmission,
                                 roomID: UUID, actorIsActive: Bool,
                                 sql: any SQLDatabase) async throws {
        try await authorizeContentWrite(
            roomID: roomID, isGroup: fresh.room.kind == "group",
            frozenAt: fresh.room.frozenAt, actorIsActive: actorIsActive,
            actorRole: admission.actorRole,
            isMuted: admission.muted != false, sql: sql)
    }
}
