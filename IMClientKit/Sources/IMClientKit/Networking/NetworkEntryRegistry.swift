import IMCore

public enum NetworkEntryBoundary: String, Hashable, Sendable { case accountHTTP, authentication, objectBytes, tcp, configuration }
public enum NetworkEntryRegistry {
    /// Explicit source ownership catches a newly introduced request builder or
    /// wire adapter that has not declared its capability boundary.
    public static let sources: [String: Set<NetworkEntryBoundary>] = [
        "RegisteredAccountHTTPTransport.swift": [.accountHTTP],
        "AccountAuthentication.swift": [.authentication],
        "HTTPAuthTransport.swift": [.authentication],
        "HTTPDeviceCredentialIssuer.swift": [.authentication],
        "HTTPDeviceRegistrationCancellationClient.swift": [.authentication],
        "HTTPDeviceRevocationClient.swift": [.authentication],
        "PasskeyAccountAssertion.swift": [.authentication],
        "PasswordLifecycleClient.swift": [.authentication],
        "HTTPDeviceSessionClient.swift": [.accountHTTP],
        "AccountOperationHTTP.swift": [.accountHTTP],
        "HTTPRemoteDeviceRevocationClient.swift": [.accountHTTP],
        "HTTPForwardPlanOperationClient.swift": [.accountHTTP],
        "HTTPGroupAvatarCommandClient.swift": [.accountHTTP],
        "HTTPGroupAvatarPresentationClient.swift": [.accountHTTP],
        "HTTPGroupInvitationClient.swift": [.accountHTTP],
        "HTTPGroupNicknamePresentationClient.swift": [.accountHTTP],
        "HTTPMessageMutationOperationClient.swift": [.accountHTTP],
        "ProtobufSyncTransport+MessageSendOperations.swift": [.tcp],
        "HTTPNameOperationClient.swift": [.accountHTTP],
        "HTTPOwnProfileClient.swift": [.accountHTTP],
        "HTTPPersonalPreferenceRecoveryClient.swift": [.accountHTTP],
        "HTTPProfilePresentationClient.swift": [.accountHTTP],
        "HTTPPublicIdentityDirectory.swift": [.accountHTTP],
        "HTTPPushEndpointClient.swift": [.accountHTTP],
        "HTTPPushNotificationResolveClient.swift": [.authentication],
        "HTTPResourceUploadClient.swift": [.accountHTTP, .objectBytes],
        "HTTPRoomResourceDirectoryClient.swift": [.accountHTTP],
        "MediaTransfer.swift": [.accountHTTP, .objectBytes],
        "ReadReceiptOperationClient.swift": [.accountHTTP],
        "ResourceImportClient.swift": [.accountHTTP],
        "HTTPFavoriteSnapshotClient.swift": [.accountHTTP],
        "SessionHTTPAuthorization.swift": [.accountHTTP, .authentication],
        "BackgroundTransferCoordinator.swift": [.objectBytes],
        "BackgroundDownloadRequest.swift": [.objectBytes],
        "NativeBackgroundSession.swift": [.objectBytes],
        "RangeDownloadTransport.swift": [.objectBytes],
        "VerifiedMediaRange.swift": [.objectBytes],
        "BoundedFileUpload.swift": [.objectBytes],
        "FoundationHTTPSession.swift": [.accountHTTP],
        "SecureURLSession.swift": [.configuration]
    ]
    /// A new Core kind makes this switch non-exhaustive. HTTP recovery does not
    /// turn a TCP domain command into a generic HTTP replay.
    public static func boundaries(for kind: OperationKind) -> Set<NetworkEntryBoundary> {
        switch kind {
        case .withdrawMessage, .editMessage, .forwardMessage,
             .profileUpdate, .contactAlias, .groupNickname, .groupInvite, .groupJoinRequest,
             .groupJoinDecision, .mediaUpload, .groupAvatar, .memberMute, .moderatedMemberRemoval, .membership, .pinnedMessage, .groupAnnouncement, .groupPermission, .groupRole, .groupOwnership, .groupDissolution, .groupRoom, .relationship, .userBlock, .strangerMessagePreference, .userAddPreference, .readReceiptPreference, .liveActivityPreference, .directRoom, .moderation: [.accountHTTP]
        case .sendMessage: [.tcp]
        case .readReceipt, .conversationPreference: [.tcp, .accountHTTP]
        }
    }
}
