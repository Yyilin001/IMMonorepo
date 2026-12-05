import IMServerContracts
import Foundation
import IMCore

extension PostgresSocialRelationshipStore: SocialOperationHandling {
    public func loadSocialOperationSnapshot(actorUserID: UserID, targetUserID: UserID) async throws -> SocialOperationSnapshot {
        do { return try await socialOperationSnapshot(actorUserID: actorUserID, targetUserID: targetUserID) }
        catch SocialRelationshipStoreError.actorInactive { throw HTTPOperationError.actorInactive }
    }
}
extension PostgresAccountPreferenceOperationStore: AccountPreferenceOperationHandling {
    public func loadAccountPreferenceSnapshot(ownerUserID: UserID, kind: OperationKind) async throws -> AccountPreferenceSnapshot {
        do { return try await snapshot(ownerUserID: ownerUserID, kind: kind) }
        catch SocialRelationshipStoreError.actorInactive { throw HTTPOperationError.actorInactive }
    }
}
extension PostgresDirectRoomOperationStore: DirectRoomOperationHandling {}
extension PostgresGroupCreationOperationStore: GroupCreationOperationHandling {}
