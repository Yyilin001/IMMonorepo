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

/// 仅为本机已有关系或可读私聊提供首帧资料，不授予任何网络读取权限。
struct LocalDirectoryProfile: Sendable {
    let identity: PublicIdentity?
    let revision: UInt64
    let avatar: MediaID?
    let isContact: Bool
    let hasDirectRoom: Bool
}

public struct LocalProfileDisplaySnapshot: Sendable {
    public let records: [ProfileViewLookupKey: LocalProfileDisplay]
    public let deniedKeys: Set<ProfileViewLookupKey>
    public let deniedUsers: Set<UserID>
    let basics: [UserID: LocalProfileDisplayBasics]
    let directory: [UserID: LocalDirectoryProfile]

    init(records: [ProfileViewLookupKey: LocalProfileDisplay] = [:],
         deniedKeys: Set<ProfileViewLookupKey> = [], deniedUsers: Set<UserID> = [],
         basics: [UserID: LocalProfileDisplayBasics] = [:],
         directory: [UserID: LocalDirectoryProfile] = [:]) {
        self.directory = directory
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
    private func entry(for key: ProfileViewLookupKey) -> LocalDirectoryProfile? {
        guard let entry = directory[key.userID] else { return nil }
        switch key.context {
        case .relationship: return entry.isContact ? entry : nil
        case .directConversation: return entry.hasDirectRoom ? entry : nil
        case .room, .groupJoinReview: return nil
        }
    }

    public func avatarMediaID(for key: ProfileViewLookupKey) -> MediaID? {
        guard !deniedKeys.contains(key), !deniedUsers.contains(key.userID) else { return nil }
        let basic = basics[key.userID]
        if let entry = entry(for: key) {
            // 联系人和私聊共享本地头像。更新版本已移除头像时不能退回旧图。
            if let basic, basic.profileRevision.rawValue >= entry.revision { return basic.avatarMediaID }
            return entry.avatar
        }
        guard let id = records[key]?.avatarMediaID, basic?.avatarMediaID == id else { return nil }
        return id
    }

    public func value(for key: ProfileViewLookupKey) -> Value? {
        guard !deniedKeys.contains(key), !deniedUsers.contains(key.userID) else { return nil }
        let basic = basics[key.userID]
        let projected = entry(for: key)
        let identity: PublicIdentity
        if let basic, basic.profileRevision.rawValue >= (projected?.revision ?? 0) {
            identity = basic.identity
        } else if let local = projected?.identity {
            identity = local
        } else { return nil }
        let scoped = records[key]
        let permitsRemark: Bool = switch key.context {
        case .directConversation, .relationship: true
        case .room, .groupJoinReview: scoped?.alias != nil
        }
        let name = (permitsRemark ? basic?.alias?.remarkName : nil)
            ?? scoped?.member?.groupNickname ?? identity.displayName
        return .init(name: name, identity: identity)
    }
}
