import Foundation
import IMCore
import IMActorContracts

/// Room operations retain their caller identity and durable recovery contract.
/// Adapters own routing, deadlines and validation of returned receipts.
public protocol MessageSendOperationHandling: Sendable {
    func sendOperation(_ command: MessageSendOperationCommand) async throws -> MessageSendOperationRecoveryResult
    func recoverSendOperation(_ request: MessageSendOperationRecoveryRequest) async throws -> MessageSendOperationRecoveryResult
}

public protocol MessageMutationOperationHandling: Sendable {
    func editOperation(_ command: MessageEditOperationCommand) async throws -> MessageMutationRecoveryResult
    func withdrawOperation(_ command: MessageWithdrawalOperationCommand) async throws -> MessageMutationRecoveryResult
    func recoverMutation(_ request: MessageMutationRecoveryRequest) async throws -> MessageMutationRecoveryResult
}

public protocol MemberAdministrationOperationHandling: Sendable {
    func admitMemberAdministration(_ intent: MemberAdministrationIntent) async throws -> MemberAdministrationAdmissionResult
    func submitMemberAdministration(_ input: MemberAdministrationCommand) async throws -> MemberAdministrationRecoveryResult
    func recoverMemberAdministration(_ input: MemberAdministrationRecoveryRequest) async throws -> MemberAdministrationRecoveryResult
}

public protocol MembershipOperationHandling: Sendable {
    func admitMembershipOperation(_ intent: MembershipIntent) async throws -> MembershipAdmissionResult
    func submitMembershipOperation(_ input: MembershipOperationCommand) async throws -> MembershipRecoveryResult
    func recoverMembershipOperation(_ input: MembershipRecoveryRequest) async throws -> MembershipRecoveryResult
}

public protocol GroupCapabilityOperationHandling: Sendable {
    func admitGroupCapability(_ intent: GroupCapabilityIntent) async throws -> GroupCapabilityAdmissionResult
    func submitGroupCapability(_ input: GroupCapabilityCommand) async throws -> GroupCapabilityRecoveryResult
    func recoverGroupCapability(_ input: GroupCapabilityRecoveryRequest) async throws -> GroupCapabilityRecoveryResult
    func pinnedBaseline(actorUserID: UserID, roomID: RoomID, messageID: MessageID) async throws -> PinnedMessageBaseline
}

public protocol MessageModerationOperationHandling: Sendable {
    func messageModerationBaseline(_ query: MessageModerationBaselineQuery) async throws -> MessageModerationBaseline
    func admitMessageModeration(_ intent: MessageModerationIntent) async throws -> MessageModerationAdmissionResult
    func submitMessageModeration(_ input: MessageModerationCommand) async throws -> MessageModerationRecoveryResult
    func recoverMessageModeration(_ input: MessageModerationRecoveryRequest) async throws -> MessageModerationRecoveryResult
}

public protocol PersonalPreferenceRecovering: Sendable {
    func recoverPersonalPreference(actorUserID: UserID, request: PersonalPreferenceRecoveryRequest) async throws -> PersonalPreferenceRecoveryResult
}

public protocol ReadReceiptRecovering: Sendable {
    func recoverReadReceipt(_ request: ReadReceiptRecoveryRequest) async throws -> ReadReceiptRecoveryResult
}

public protocol GroupInvitationOperationHandling: Sendable {
    func operationBaseline(roomID: RoomID, actorUserID: UserID, deadline: ContinuousClock.Instant) async throws -> GroupInvitationOperationBaseline
    func admitOperation(_ request: GroupInvitationAdmissionRequest, deadline: ContinuousClock.Instant) async throws -> GroupInvitationAdmissionResult
    func submitOperation(_ input: GroupInvitationSubmission, deadline: ContinuousClock.Instant) async throws -> GroupInvitationOperationRecoveryResult
    func recoverOperation(_ input: GroupInvitationRecoveryRequest, deadline: ContinuousClock.Instant) async throws -> GroupInvitationOperationRecoveryResult
}
