import IMClientKit
import Foundation
import IMCore

/// 列表、搜索与详情功能共用的读取侧依赖。
struct ConversationProjectionDependencies {
    /// 会话数据源。
    let dataSource: any ConversationDataSource
    /// 消息搜索实现。
    let messageSearcher: (any ConversationMessageSearching)?
    /// 群公告读取实现。
    let groupAnnouncementReader: (any GroupAnnouncementReading)?
    /// 群角色策略读取实现。
    let groupRolePolicyReader: (any GroupRolePolicyAccessing)?

    /// 组合读取侧依赖。
    ///
    /// - Parameters:
    ///   - dataSource: 会话数据源。
    ///   - messageSearcher: 消息搜索实现。
    ///   - groupAnnouncementReader: 群公告读取实现。
    ///   - groupRolePolicyReader: 群角色策略读取实现。
    init(
        dataSource: any ConversationDataSource,
        messageSearcher: (any ConversationMessageSearching)? = nil,
        groupAnnouncementReader: (any GroupAnnouncementReading)? = nil,
        groupRolePolicyReader: (any GroupRolePolicyAccessing)? = nil
    ) {
        self.dataSource = dataSource
        self.messageSearcher = messageSearcher
        self.groupAnnouncementReader = groupAnnouncementReader
        self.groupRolePolicyReader = groupRolePolicyReader
    }
}

/// 消息与单会话命令依赖。
///
/// 把这些命令集中在一起，使列表组合层无需了解详情存储的每一个字段。
struct ConversationMessageDependencies {
    let sender: (any ConversationSending)?
    let withdrawer: (any MessageWithdrawing)?
    let editor: (any MessageEditing)?
    let readReceiptReporter: (any ConversationReadReporting)?
    let stateChanger: (any ConversationStateChanging)?
    let favoriteSnapshots: FavoriteSnapshotService?
    let moderator: MessageModerationOperationService?
    let groupPinner: (any GroupMessagePinning)?
    let forwarder: (any MessageForwarding)?

    init(
        sender: (any ConversationSending)? = nil,
        withdrawer: (any MessageWithdrawing)? = nil,
        editor: (any MessageEditing)? = nil,
        readReceiptReporter: (any ConversationReadReporting)? = nil,
        stateChanger: (any ConversationStateChanging)? = nil,
        favoriteSnapshots: FavoriteSnapshotService? = nil,
        moderator: MessageModerationOperationService? = nil,
        groupPinner: (any GroupMessagePinning)? = nil,
        forwarder: (any MessageForwarding)? = nil
    ) {
        self.sender = sender
        self.withdrawer = withdrawer
        self.editor = editor
        self.readReceiptReporter = readReceiptReporter
        self.stateChanger = stateChanger
        self.favoriteSnapshots = favoriteSnapshots
        self.moderator = moderator
        self.groupPinner = groupPinner
        self.forwarder = forwarder
    }
}

/// 群生命周期、策略、成员与审核相关依赖。
struct ConversationGroupDependencies {
    let announcementManager: (any GroupAnnouncementManaging)?
    let memberRoleChanger: (any GroupMemberRoleChanging)?
    let rolePolicyChanger: (any GroupRolePolicyChanging)?
    let readReceiptReader: (any GroupReadReceiptReading)?
    let conversationCreator: (any GroupConversationCreating)?
    let memberDirectory: (any GroupMemberDirectoryReading)?
    let membershipChanger: (any GroupMembershipChanging)?
    let memberMuter: (any GroupMemberMuting)?
    let moderatedMemberRemover: (any ModeratedGroupMemberRemoving)?
    let avatarManager: (any GroupAvatarManaging)?
    let nameOperations: ProfileNameService?

    init(
        announcementManager: (any GroupAnnouncementManaging)? = nil,
        memberRoleChanger: (any GroupMemberRoleChanging)? = nil,
        rolePolicyChanger: (any GroupRolePolicyChanging)? = nil,
        readReceiptReader: (any GroupReadReceiptReading)? = nil,
        conversationCreator: (any GroupConversationCreating)? = nil,
        memberDirectory: (any GroupMemberDirectoryReading)? = nil,
        membershipChanger: (any GroupMembershipChanging)? = nil,
        memberMuter: (any GroupMemberMuting)? = nil,
        moderatedMemberRemover: (any ModeratedGroupMemberRemoving)? = nil,
        avatarManager: (any GroupAvatarManaging)? = nil,
        nameOperations: NameOperationService? = nil,
        profileNames: ProfileNameService? = nil
    ) {
        self.announcementManager = announcementManager
        self.memberRoleChanger = memberRoleChanger
        self.rolePolicyChanger = rolePolicyChanger
        self.readReceiptReader = readReceiptReader
        self.conversationCreator = conversationCreator
        self.memberDirectory = memberDirectory
        self.membershipChanger = membershipChanger
        self.memberMuter = memberMuter
        self.moderatedMemberRemover = moderatedMemberRemover
        self.avatarManager = avatarManager
        self.nameOperations = profileNames ?? nameOperations.map { ProfileNameService(service: $0) }
    }
}

struct ConversationDiscoveryDependencies {
    let directConversationOpener: (any DirectConversationOpening)?
    let publicIdentityResolver: (any ConversationPublicIdentityResolving)?

    init(
        directConversationOpener: (any DirectConversationOpening)? = nil,
        publicIdentityResolver: (any ConversationPublicIdentityResolving)? = nil
    ) {
        self.directConversationOpener = directConversationOpener
        self.publicIdentityResolver = publicIdentityResolver
    }
}

struct ConversationMediaDependencies {
    let attachmentStager: (any ConversationAttachmentStaging)?
    let resourceSender: (any DurableConversationSending)?
    let downloader: (any ConversationMediaDownloading)?
    let thumbnails: LocalMediaThumbnailCache?

    init(
        attachmentStager: (any ConversationAttachmentStaging)? = nil,
        resourceSender: (any DurableConversationSending)? = nil,
        downloader: (any ConversationMediaDownloading)? = nil,
        thumbnails: LocalMediaThumbnailCache? = nil
    ) {
        self.attachmentStager = attachmentStager
        self.resourceSender = resourceSender
        self.downloader = downloader
        self.thumbnails = thumbnails
    }
}

struct ConversationRuntimeDependencies {
    let roomSubscriptions: RoomSubscriptionCoordinator?
    let liveActivity: (any ConversationLiveActivityManaging)?
    let projectionChangeNotifier: ProjectionChangeNotifier?
    let activeHybridGroupSynchronizer: (any ActiveHybridGroupSynchronizing)?
    let prioritizeVisibleRooms: (@Sendable ([RoomID]) async -> Void)?

    init(
        liveActivity: (any ConversationLiveActivityManaging)? = nil,
        projectionChangeNotifier: ProjectionChangeNotifier? = nil,
        activeHybridGroupSynchronizer: (any ActiveHybridGroupSynchronizing)? = nil,
        roomSubscriptions: RoomSubscriptionCoordinator? = nil,
        prioritizeVisibleRooms: (@Sendable ([RoomID]) async -> Void)? = nil
    ) {
        self.liveActivity = liveActivity
        self.roomSubscriptions = roomSubscriptions
        self.projectionChangeNotifier = projectionChangeNotifier
        self.activeHybridGroupSynchronizer = activeHybridGroupSynchronizer
        self.prioritizeVisibleRooms = prioritizeVisibleRooms
    }
}

/// 已认证的会话功能边界。
///
/// 应用组合层只创建一次该环境，列表与详情存储收到的是内聚的能力分组，
/// 而不是几十个彼此无关的构造参数。
struct ConversationFeatureEnvironment {
    let userID: String
    let projections: ConversationProjectionDependencies
    let messages: ConversationMessageDependencies
    let groups: ConversationGroupDependencies
    let discovery: ConversationDiscoveryDependencies
    let media: ConversationMediaDependencies
    let runtime: ConversationRuntimeDependencies

    init(
        userID: String,
        projections: ConversationProjectionDependencies,
        messages: ConversationMessageDependencies = .init(),
        groups: ConversationGroupDependencies = .init(),
        discovery: ConversationDiscoveryDependencies = .init(),
        media: ConversationMediaDependencies = .init(),
        runtime: ConversationRuntimeDependencies = .init()
    ) {
        self.userID = userID
        self.projections = projections
        self.messages = messages
        self.groups = groups
        self.discovery = discovery
        self.media = media
        self.runtime = runtime
    }
}

struct ConversationDetailContext {
    let presentationKey: ProfileViewLookupKey?
    let roomID: String
    let title: String
    let kind: ConversationKind
    let makeForwardTargets: @MainActor () -> [ConversationForwardTarget]
    let initialDraft: String?
    let initialMentionHandles: String?

    init(
        roomID: String,
        title: String = "会话",
        kind: ConversationKind,
        makeForwardTargets: @escaping @MainActor () -> [ConversationForwardTarget] = { [] },
        initialDraft: String? = nil,
        initialMentionHandles: String? = nil,
        presentationKey: ProfileViewLookupKey? = nil
    ) {
        self.presentationKey = presentationKey
        self.roomID = roomID
        self.title = title
        self.kind = kind
        self.makeForwardTargets = makeForwardTargets
        self.initialDraft = initialDraft
        self.initialMentionHandles = initialMentionHandles
    }
}
