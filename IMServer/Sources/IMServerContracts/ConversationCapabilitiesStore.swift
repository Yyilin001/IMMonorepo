import Foundation
import IMCore

public enum ConversationCapabilitiesStoreError: Error, Equatable, Sendable {
    case roomNotFound, actorNotMember, invalidTimestamp, corruptPersistenceState,
        operationPayloadMismatch
}
public protocol ConversationCapabilitiesStore: Sendable {
    func setConversationState(actorUserID: UserID, command: ConversationStateCommand, now: Date) async throws
        -> PersonalPreferenceReceipt
    func recover(actorUserID: UserID, request: PersonalPreferenceRecoveryRequest, now: Date) async throws
        -> PersonalPreferenceRecoveryResult
}
