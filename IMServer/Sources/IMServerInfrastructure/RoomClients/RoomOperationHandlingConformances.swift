import IMServerContracts

extension RoomRefMessagingClient: MessageMutationOperationHandling {}
extension RoomRefAdministrationClient: MemberAdministrationOperationHandling,
    MembershipOperationHandling, GroupCapabilityOperationHandling,
    MessageModerationOperationHandling, PersonalPreferenceRecovering {}
extension RoomRefQueryClient: ReadReceiptRecovering {}
