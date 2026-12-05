@testable import IMServerContracts
import FluentKit
import Foundation
import IMCore
@testable import IMServerInfrastructure

protocol SocialSnapshotTestReading {
    func socialOperationSnapshot(actorUserID: UserID, targetUserID: UserID) async throws -> SocialOperationSnapshot
}
extension PostgresSocialRelationshipStore: SocialSnapshotTestReading {}
extension PostgresSocialRelationshipPersistence: SocialSnapshotTestReading {}

extension SocialSnapshotTestReading {
    /// Freezes a freshly observed baseline for a new fixture operation. Tests
    /// of replay retain the returned command and call submitSocialOperation.
    func freezeSocialFixture(actorUserID: UserID, targetUserID: UserID,
        operation: OperationReference, action: SocialOperationAction, now: Date) async throws -> SocialOperationCommand {
        let baseline = try await socialOperationSnapshot(actorUserID: actorUserID, targetUserID: targetUserID)
        let revision = action.kind == .relationship ? baseline.relationshipRevision : baseline.blockRevision
        guard let milliseconds = UInt64(exactly: try gatewayMilliseconds(now)) else { throw SocialRelationshipStoreError.corruptPersistenceState }
        let window = CommandPolicy.registered(for: action.kind).firstSubmissionWindowMilliseconds!
        guard milliseconds <= UInt64(Int64.max)-window else { throw SocialRelationshipStoreError.corruptPersistenceState }
        return try .init(identity: .init(accountID: actorUserID, scope: .userPair(actorUserID, targetUserID), operation: operation),
            action: action, expectedRevision: revision, firstSubmissionDeadlineMilliseconds: milliseconds + window)
    }

}

extension PostgresSocialRelationshipStore {
    func executeSocialFixture(actorUserID: UserID, targetUserID: UserID,
        operation: OperationReference, action: SocialOperationAction, now: Date) async throws -> SocialOperationRecoveryResult {
        let command = try await freezeSocialFixture(actorUserID: actorUserID, targetUserID: targetUserID,
            operation: operation, action: action, now: now)
        return try await submitSocialOperation(command)
    }
}

protocol AccountPreferenceTestOperating {
    func snapshot(ownerUserID: UserID, kind: OperationKind) async throws -> AccountPreferenceSnapshot
    func submit(_ command: AccountPreferenceCommand, now: Date) async throws -> AccountPreferenceRecoveryResult
}
extension PostgresAccountPreferenceOperationStore: AccountPreferenceTestOperating {}
extension PostgresAccountPreferencePersistence: AccountPreferenceTestOperating {}

extension AccountPreferenceTestOperating {
    /// Initial authority observation only; replay tests retain this command.
    func freezePreferenceFixture(owner: UserID, operation: OperationReference,
        value: AccountPreferenceValue, now: Date) async throws -> AccountPreferenceCommand {
        let baseline = try await snapshot(ownerUserID: owner, kind: value.kind)
        guard let milliseconds = UInt64(exactly: try gatewayMilliseconds(now)), milliseconds <= UInt64(Int64.max)-120_000 else {
            throw AccountPreferenceValidationError.invalidCommand
        }
        return try .init(identity: .init(accountID: owner, scope: .account(owner), operation: operation),
            value: value, expectedRevision: baseline.revision, firstSubmissionDeadlineMilliseconds: milliseconds + 120_000)
    }

    func executePreferenceFixture(owner: UserID, operation: OperationReference,
        value: AccountPreferenceValue, now: Date) async throws -> AccountPreferenceRecoveryResult {
        let command = try await freezePreferenceFixture(owner: owner, operation: operation, value: value, now: now)
        return try await submit(command, now: now)
    }
}
