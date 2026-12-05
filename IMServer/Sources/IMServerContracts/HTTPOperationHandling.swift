import Foundation
import IMCore

/// Account-owned operations exposed to HTTP without a persistence dependency.
public enum HTTPOperationError: Error {
    case actorInactive
}

public protocol SocialOperationHandling: Sendable {
    func loadSocialOperationSnapshot(actorUserID: UserID, targetUserID: UserID) async throws -> SocialOperationSnapshot
    func submitSocialOperation(_ command: SocialOperationCommand) async throws -> SocialOperationRecoveryResult
    func recoverSocialOperation(_ request: SocialOperationRecoveryRequest, now: Date) async throws -> SocialOperationRecoveryResult
}

public protocol AccountPreferenceOperationHandling: Sendable {
    func loadAccountPreferenceSnapshot(ownerUserID: UserID, kind: OperationKind) async throws -> AccountPreferenceSnapshot
    func submit(_ command: AccountPreferenceCommand, now: Date) async throws -> AccountPreferenceRecoveryResult
    func recover(_ request: AccountPreferenceRecoveryRequest, now: Date) async throws -> AccountPreferenceRecoveryResult
}

public protocol DirectRoomOperationHandling: Sendable {
    func submit(_ command: DirectRoomOperationCommand, now: Date, deadline: ContinuousClock.Instant) async throws -> DirectRoomOperationResult
    func recover(_ request: DirectRoomOperationRecoveryRequest, now: Date, deadline: ContinuousClock.Instant) async throws -> DirectRoomOperationResult
}

public protocol GroupCreationOperationHandling: Sendable {
    func begin(_ intent: GroupCreationIntent, now: Date) async throws -> GroupCreationOperationResult
    func append(_ request: GroupCreationAppendRequest, now: Date) async throws -> GroupCreationOperationResult
    func finalize(_ intent: GroupCreationIntent, now: Date, deadline: ContinuousClock.Instant) async throws -> GroupCreationOperationResult
    func recover(_ request: GroupCreationRecoveryRequest, now: Date) async throws -> GroupCreationOperationResult
}
