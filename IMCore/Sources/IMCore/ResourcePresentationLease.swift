import Foundation

/// 服务端返回的有界展示许可，不是下载能力，也不是服务端授权 witness。
/// 客户端还须绑定本地 account epoch/page activation；切后台、离页或失效事件会提前终止。
public struct PresentationAccessLease: Equatable, Codable, Sendable {
    public static let maximumLifetimeMilliseconds: Int64 = 300_000
    public let actorUserID: UserID
    public let deviceID: DeviceID
    public let key: ProfileViewLookupKey
    public let profileRevision: ProfileRevision
    public let visibilityRevision: ProfileRevision
    public let contextRevision: UInt64
    public let authorityVersion: PresentationAuthorityVersion
    public let observedAtUnixMilliseconds: Int64
    public let validUntilUnixMilliseconds: Int64
    public var observedAt: Date { ResourceTime.date(observedAtUnixMilliseconds) }
    public var validUntil: Date { ResourceTime.date(validUntilUnixMilliseconds) }

    public init(actorUserID: UserID, deviceID: DeviceID, key: ProfileViewLookupKey,
                profileRevision: ProfileRevision, visibilityRevision: ProfileRevision,
                contextRevision: UInt64, authorityVersion: PresentationAuthorityVersion, observedAt: Date, validUntil: Date) throws {
        try self.init(actorUserID: actorUserID, deviceID: deviceID, key: key, profileRevision: profileRevision,
                      visibilityRevision: visibilityRevision, contextRevision: contextRevision, authorityVersion: authorityVersion,
                      observedAtUnixMilliseconds: ResourceTime.milliseconds(observedAt),
                      validUntilUnixMilliseconds: ResourceTime.milliseconds(validUntil))
    }

    private init(actorUserID: UserID, deviceID: DeviceID, key: ProfileViewLookupKey,
                 profileRevision: ProfileRevision, visibilityRevision: ProfileRevision,
                 contextRevision: UInt64, authorityVersion: PresentationAuthorityVersion,
                 observedAtUnixMilliseconds: Int64, validUntilUnixMilliseconds: Int64) throws {
        let duration = validUntilUnixMilliseconds.subtractingReportingOverflow(observedAtUnixMilliseconds)
        guard !duration.overflow, duration.partialValue > 0,
              duration.partialValue <= Self.maximumLifetimeMilliseconds, contextRevision <= UInt64(Int64.max),
              authorityVersion.matches(key.context), authorityVersion.membershipRevision == contextRevision
        else { throw ResourceValidationError.invalidPresentationLease }
        self.actorUserID = actorUserID
        self.deviceID = deviceID
        self.key = key
        self.profileRevision = profileRevision
        self.visibilityRevision = visibilityRevision
        self.contextRevision = contextRevision
        self.authorityVersion = authorityVersion
        self.observedAtUnixMilliseconds = observedAtUnixMilliseconds
        self.validUntilUnixMilliseconds = validUntilUnixMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case actorUserID, deviceID, key, profileRevision, visibilityRevision, contextRevision, authorityVersion
        case observedAtUnixMilliseconds, validUntilUnixMilliseconds
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(actorUserID: values.decode(UserID.self, forKey: .actorUserID), deviceID: values.decode(DeviceID.self, forKey: .deviceID),
                      key: values.decode(ProfileViewLookupKey.self, forKey: .key), profileRevision: values.decode(ProfileRevision.self, forKey: .profileRevision),
                      visibilityRevision: values.decode(ProfileRevision.self, forKey: .visibilityRevision), contextRevision: values.decode(UInt64.self, forKey: .contextRevision),
                      authorityVersion: values.decode(PresentationAuthorityVersion.self, forKey: .authorityVersion),
                      observedAtUnixMilliseconds: values.decode(Int64.self, forKey: .observedAtUnixMilliseconds),
                      validUntilUnixMilliseconds: values.decode(Int64.self, forKey: .validUntilUnixMilliseconds))
    }
}

/// 仅对 lease 指定的用户、设备、上下文有效的展示值。下载目标独立交付且不得持久化。
public struct AuthorizedProfilePresentation: Equatable, Codable, Sendable {
    public let view: ProfileView
    public let lease: PresentationAccessLease
    /// Room-local content under this same recipient/context lease. Nil means
    /// no nickname row; a cleared nickname retains its nonzero row revision.
    public let groupMember: GroupMemberPresentation?
    /// Private owner field bound to this recipient and target. A cleared row retains its revision.
    public let contactAlias: ContactAlias?

    public init(view: ProfileView, lease: PresentationAccessLease,
                groupMember: GroupMemberPresentation? = nil, contactAlias: ContactAlias? = nil) throws {
        guard view.userID == lease.key.userID, view.revision == lease.profileRevision,
              view.visibilityRevision == lease.visibilityRevision
        else { throw ResourceValidationError.invalidPresentationLease }
        self.view = try ProfileView(userID: view.userID, publicIdentity: view.publicIdentity,
                                     avatar: view.avatar, state: view.state, revision: view.revision,
                                     visibilityRevision: view.visibilityRevision)
        if let groupMember {
            guard view.state == .active, case .room(let room) = lease.key.context,
                  groupMember.roomID == room, groupMember.userID == view.userID,
                  try GroupMemberPresentation(roomID: room, userID: view.userID,
                    groupNickname: groupMember.groupNickname, revision: groupMember.revision) == groupMember
            else { throw ResourceValidationError.invalidPresentationLease }
        }
        if let contactAlias {
            guard view.state == .active, contactAlias.ownerUserID == lease.actorUserID,
                  contactAlias.targetUserID == view.userID, contactAlias.ownerUserID != contactAlias.targetUserID,
                  try ContactAlias(ownerUserID: contactAlias.ownerUserID, targetUserID: view.userID,
                    remarkName: contactAlias.remarkName, revision: contactAlias.revision) == contactAlias
            else { throw ResourceValidationError.invalidPresentationLease }
        }
        self.lease = lease
        self.groupMember = groupMember
        self.contactAlias = contactAlias
    }

    private enum CodingKeys: String, CodingKey { case view, lease, groupMember, contactAlias }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(view: values.decode(ProfileView.self, forKey: .view), lease: values.decode(PresentationAccessLease.self, forKey: .lease),
                      groupMember: values.decodeIfPresent(GroupMemberPresentation.self, forKey: .groupMember),
                      contactAlias: values.decodeIfPresent(ContactAlias.self, forKey: .contactAlias))
    }
}
