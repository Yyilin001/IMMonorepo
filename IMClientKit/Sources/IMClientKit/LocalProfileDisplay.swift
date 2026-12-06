import Foundation
import IMCore

/// Account-local display facts. No avatar capability, URL, token or access lease
/// is stored here. These facts never authorize fetching protected resources.
public struct LocalProfileDisplay: Codable, Equatable, Sendable {
    public let key: ProfileViewLookupKey
    public let identity: PublicIdentity
    public let avatarMediaID: MediaID?
    public let profileRevision: ProfileRevision
    public let visibilityRevision: ProfileRevision
    public let contextRevision: UInt64
    public let alias: ContactAlias?
    public let member: GroupMemberPresentation?
    public let observedAt: Int64

    init?(_ presentation: AuthorizedProfilePresentation) {
        guard presentation.view.state == .active, let identity = presentation.view.publicIdentity else { return nil }
        key = presentation.lease.key; self.identity = identity
        avatarMediaID = presentation.view.avatar?.mediaID
        profileRevision = presentation.view.revision; visibilityRevision = presentation.view.visibilityRevision
        contextRevision = presentation.lease.contextRevision; alias = presentation.contactAlias
        member = presentation.groupMember; observedAt = presentation.lease.observedAtUnixMilliseconds
    }

    func supersedes(_ previous: Self) -> Bool {
        profileRevision >= previous.profileRevision && visibilityRevision >= previous.visibilityRevision
            && contextRevision >= previous.contextRevision && observedAt >= previous.observedAt
            && (alias?.revision.rawValue ?? 0) >= (previous.alias?.revision.rawValue ?? 0)
            && (member?.revision.rawValue ?? 0) >= (previous.member?.revision.rawValue ?? 0)
    }
}

/// Public identity and the account's own remark outlive individual page/context
/// entries. Denying one room cannot roll another screen back to an older name.
struct LocalProfileDisplayBasics: Codable, Sendable {
    let identity: PublicIdentity
    let avatarMediaID: MediaID?
    let profileRevision: ProfileRevision
    let visibilityRevision: ProfileRevision
    let alias: ContactAlias?
    init(_ record: LocalProfileDisplay, previous: Self? = nil) {
        let newer = previous.map { record.profileRevision >= $0.profileRevision && record.visibilityRevision >= $0.visibilityRevision } ?? true
        avatarMediaID = newer ? record.avatarMediaID : previous?.avatarMediaID
        identity = newer ? record.identity : previous!.identity
        profileRevision = newer ? record.profileRevision : previous!.profileRevision
        visibilityRevision = newer ? record.visibilityRevision : previous!.visibilityRevision
        if let incoming = record.alias, previous?.alias.map({ incoming.revision >= $0.revision }) ?? true { alias = incoming }
        else { alias = previous?.alias }
    }
}

public struct LocalProfileDisplaySnapshot: Sendable {
    public let records: [ProfileViewLookupKey: LocalProfileDisplay]
    public let deniedKeys: Set<ProfileViewLookupKey>
    public let deniedUsers: Set<UserID>
    let basics: [UserID: LocalProfileDisplayBasics]

    init(records: [ProfileViewLookupKey: LocalProfileDisplay] = [:],
         deniedKeys: Set<ProfileViewLookupKey> = [], deniedUsers: Set<UserID> = [],
         basics: [UserID: LocalProfileDisplayBasics] = [:]) {
        self.records = records; self.deniedKeys = deniedKeys; self.deniedUsers = deniedUsers
        var merged = basics
        // 已保存的用户资料包含最近一次确认的头像。旧范围可能版本相同却缺少头像，
        // 不能按字典遍历顺序覆盖它。仅为缺失的用户资料从范围记录恢复。
        let missing = records.values.filter { basics[$0.key.userID] == nil }
        for record in missing.sorted(by: { $0.observedAt < $1.observedAt }) {
            merged[record.key.userID] = .init(record, previous: merged[record.key.userID])
        }
        self.basics = merged
    }

    public struct Value: Sendable, Equatable {
        public let name: String
        public let identity: PublicIdentity
    }
    /// 只展示该范围曾获得的头像。其他范围观察到删除或换图后，不再复用旧图。
    public func avatarMediaID(for key: ProfileViewLookupKey) -> MediaID? {
        guard !deniedKeys.contains(key), !deniedUsers.contains(key.userID),
              let id = records[key]?.avatarMediaID, basics[key.userID]?.avatarMediaID == id else { return nil }
        return id
    }
    public func value(for key: ProfileViewLookupKey) -> Value? {
        guard !deniedKeys.contains(key), !deniedUsers.contains(key.userID),
              let publicProfile = basics[key.userID] else { return nil }
        // Public names and the current account's own contact remarks are shared
        // by contact/direct screens. A room uses remarks only where its exact
        // presentation allowed them; group nicknames never cross rooms.
        let scoped = records[key]
        let permitsRemark: Bool = switch key.context {
        case .directConversation, .relationship: true
        case .room, .groupJoinReview: scoped?.alias != nil
        }
        let name = (permitsRemark ? publicProfile.alias?.remarkName : nil)
            ?? scoped?.member?.groupNickname ?? publicProfile.identity.displayName
        return .init(name: name, identity: publicProfile.identity)
    }
}
