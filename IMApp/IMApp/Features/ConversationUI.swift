import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit
import AVKit
import UniformTypeIdentifiers

/// 面向应用的值类型会话种类。
///
/// 界面不会直接读取 SQLite 行或同步事件载荷，从而使导航与渲染保持可测试。
enum ConversationKind: Hashable, Sendable {
    /// 已获得授权且有界公开身份投影的私聊房间。
    case direct(accountKind: AccountKind)
    /// 带精简房间资料投影的群房间。
    case group
    /// 消息先于其房间投影到达。
    ///
    /// 这类房间应当保持可读，但不得凭空赋予其私聊账号分类。
    case unknown

    var accessibilityIdentifierComponent: String {
        switch self {
        case .direct: "direct"
        case .group: "group"
        case .unknown: "unknown"
        }
    }

    var isGroup: Bool {
        if case .group = self { true } else { false }
    }

    var directAccountKind: AccountKind? {
        if case .direct(let accountKind) = self { accountKind } else { nil }
    }
}

struct ConversationListItem: Hashable, Identifiable, Sendable {
    let presentationKey: ProfileViewLookupKey?

    let id: String
    let title: String
    let preview: String
    let lastActivity: Date
    let isOutgoing: Bool
    let kind: ConversationKind
    let isPinned: Bool
    let isArchived: Bool
    let muteUntil: Date?
    /// 展示用未读数；服务端未读经本地已读水位收窄后的结果。
    ///
    /// 轮转还没覆盖到的房间为 0：界面不显示角标，也不用本地推算冒充服务端值。
    let unreadCount: UInt64?

    init(id: String, title: String, preview: String, lastActivity: Date, isOutgoing: Bool, kind: ConversationKind, isPinned: Bool = false, isArchived: Bool = false, muteUntil: Date? = nil, unreadCount: UInt64? = nil, presentationKey: ProfileViewLookupKey? = nil) {
        self.presentationKey = presentationKey
        self.id = id
        self.title = title
        self.preview = preview
        self.lastActivity = lastActivity
        self.isOutgoing = isOutgoing
        self.kind = kind
        self.isPinned = isPinned
        self.isArchived = isArchived
        self.muteUntil = muteUntil
        self.unreadCount = unreadCount
    }
}

/// 转发选择器中展示的值类型目标。
///
/// 用户看到的是标题，不透明标识仍被限制在存储边界内部。
struct ConversationForwardTarget: Hashable, Identifiable, Sendable {
    let roomID: String
    let label: ConversationLabel

    var id: String { roomID }
}

struct ConversationMessageItem: Hashable, Identifiable, Sendable {
    let localSendIntentID: UUID?
    let senderUserID: UserID?
    let id: String
    let roomSequence: UInt64
    let revision: UInt64
    let body: MessageBody
    var text: String { body.searchableText }
    /// 来自本地投影的不透明媒体标识。
    ///
    /// 界面可以据此显示消息带有附件，但绝不会在此拿到提供方地址。
    let media: [MediaReference]
    /// 针对 `media` 的、由服务端派生的非敏感展示事实。
    ///
    /// 视图据此选择图片或文件样式，无需读取对象存储元数据，也无需假设提供方地址。
    let mediaPresentations: [MediaPresentation]
    /// 协议层的提及目标。
    ///
    /// 界面保持标识不透明，消息气泡只暴露汇总后的提及语义。
    let mentions: [MentionTarget]
    var entities: [MessageEntity] { body.entities }
    let replyTo: MessageReplyReference?
    let createdAt: Date
    let isOutgoing: Bool
    /// 由对端持久化回执投影出的私聊已读状态。
    ///
    /// 群回执详情刻意按需查询，不会在常规时间线渲染时为每一行都填充。
    let isReadByPeer: Bool
    let isWithdrawn: Bool
    let isPinnedInGroup: Bool
    let isForwarded: Bool

    init(id: String, roomSequence: UInt64 = 1, revision: UInt64, text: String, media: [MediaReference] = [], mediaPresentations: [MediaPresentation] = [], mentions: [MentionTarget] = [], entities: [MessageEntity] = [], replyTo: MessageReplyReference? = nil, createdAt: Date, isOutgoing: Bool, isWithdrawn: Bool, isReadByPeer: Bool = false, isPinnedInGroup: Bool = false, isForwarded: Bool = false, senderUserID: UserID? = nil, localSendIntentID: UUID? = nil) {
        self.init(id: id, roomSequence: roomSequence, revision: revision, body: .text(text, entities: entities),
                  media: media, mediaPresentations: mediaPresentations, mentions: mentions, replyTo: replyTo,
                  createdAt: createdAt, isOutgoing: isOutgoing, isWithdrawn: isWithdrawn, isReadByPeer: isReadByPeer,
                  isPinnedInGroup: isPinnedInGroup, isForwarded: isForwarded, senderUserID: senderUserID,
                  localSendIntentID: localSendIntentID)
    }

    init(id: String, roomSequence: UInt64 = 1, revision: UInt64, body: MessageBody, media: [MediaReference] = [], mediaPresentations: [MediaPresentation] = [], mentions: [MentionTarget] = [], replyTo: MessageReplyReference? = nil, createdAt: Date, isOutgoing: Bool, isWithdrawn: Bool, isReadByPeer: Bool = false, isPinnedInGroup: Bool = false, isForwarded: Bool = false, senderUserID: UserID? = nil, localSendIntentID: UUID? = nil) {
        self.localSendIntentID = localSendIntentID
        self.senderUserID = senderUserID
        self.id = id
        self.roomSequence = roomSequence
        self.revision = revision
        self.body = body
        self.media = media
        precondition(mediaPresentations.map(\.mediaID) == media.map(\.mediaID))
        self.mediaPresentations = mediaPresentations
        self.mentions = mentions
        self.replyTo = replyTo
        self.createdAt = createdAt
        self.isOutgoing = isOutgoing
        self.isReadByPeer = isReadByPeer
        self.isWithdrawn = isWithdrawn
        self.isPinnedInGroup = isPinnedInGroup
        self.isForwarded = isForwarded
    }

    func presentation(for media: MediaReference) -> MediaPresentation {
        guard let presentation = mediaPresentations.first(where: { $0.mediaID == media.mediaID }) else {
            preconditionFailure("message media presentation is missing")
        }
        return presentation
    }
}

/// 会话流的纯渲染联合类型。
///
/// 把活动条目与 `ConversationMessageItem` 分开，可以避免本地系统提示
/// 意外变成可回复、可转发或可产生已读回执的对象。
enum ConversationTimelineItem: Hashable, Identifiable, Sendable {
    struct Activity: Hashable, Sendable {
        enum Kind: Hashable, Sendable { case directMessageRestricted; case systemAccountReadOnly }
        let id: String
        let timelineSequence: UInt64
        let kind: Kind
        let createdAt: Date
    }

    case message(ConversationMessageItem, timelineSequence: UInt64)
    case activity(Activity)

    var id: String {
        switch self {
        case .message(let message, _): "message-\(message.id)"
        case .activity(let activity): "activity-\(activity.id)"
        }
    }

    var timelineSequence: UInt64 {
        switch self {
        case .message(_, let sequence): sequence
        case .activity(let activity): activity.timelineSequence
        }
    }

    var cursor: ConversationTimelineCursor {
        let kind: ClientTimelineItemKind = switch self { case .message: .message; case .activity: .activity }
        return .init(timelineSequence: timelineSequence, itemID: storageItemID, kind: kind)
    }

    var storageItemID: String {
        switch self {
        case .message(let message, _): message.id
        case .activity(let activity): activity.id
        }
    }
}

struct ConversationTimelineCursor: Equatable, Sendable {
    let timelineSequence: UInt64
    let itemID: String
    var kind: ClientTimelineItemKind = .message
}

enum ConversationTimelineLocation: Sendable {
    case found(page: ConversationTimelinePage, newerBoundary: ConversationTimelineCursor?)
    case withdrawn
    case unavailable
}

struct ConversationTimelinePage: Equatable, Sendable {
    let items: [ConversationTimelineItem]
    let olderCursor: ConversationTimelineCursor?
}

struct ConversationAttachmentItem: Hashable, Identifiable, Sendable {
    enum State: Hashable, Sendable {
        case staged
        case uploading
        case available(MediaReference)
        case failed
    }

    let attachment: StagedConversationAttachment
    var state: State

    var id: UUID { attachment.id }
    var displayName: String { attachment.displayName }
    var byteCount: Int64 { attachment.byteCount }
}

enum ConversationMediaDownloadState: Hashable, Sendable {
    case notDownloaded
    case downloading
    case downloaded(DownloadedConversationMedia)
    case failed
}

struct ConversationListPage: Equatable, Sendable {
    let items: [ConversationListItem]
    let nextCursor: ClientConversationListCursor?
}

/// 进入房间推进已读线所需的本地事实。
///
/// 合同 §5.4 要推进到的是**房间头**，而不是最后一条可见消息的序号：房间头包含编辑、
/// 撤回、reaction、置顶、公告、角色变更这些非消息事件，只按可见消息上报会让未读永久
/// 停在 1。两个字段都是"知道多少说多少"：本地已应用序号缺失时不推进，房间头缺失时
/// 只推进到本地已应用位置，绝不凭空推进。
struct ConversationRoomReadCheckpoint: Equatable, Sendable {
    /// 服务端摘要给出的房间头；目录还没覆盖到该房间时为空。
    let knownHead: UInt64?
    /// 本设备已应用到本地的房间序号（含非消息事件）；没有本地证据时为空。
    let appliedRoomSequence: UInt64?

    /// 两件事都不知道：界面不推进已读线。
    static let unknown = Self(knownHead: nil, appliedRoomSequence: nil)
}

protocol ConversationDataSource: Sendable {
    func allConversationSummaries(for userID: String, isArchived: Bool) async throws -> [ConversationListItem]
    func timelineWindow(in roomID: String, for userID: String, around messageID: String, before: Int, after: Int) async throws -> ConversationTimelineLocation
    /// 该房间是否已被服务端保留裁剪掉一段历史（缺口永久存在）。
    func roomLogHistoryIsIncomplete(roomID: String) async throws -> Bool
    /// 读取进入房间推进已读线所需的本地事实。
    func roomReadCheckpoint(roomID: String) async throws -> ConversationRoomReadCheckpoint
    /// 推进一次有界的未读轮转；未读不是列表渲染的前提，因此不抛错。
    func conversationSummaryPage(
        for userID: String,
        isArchived: Bool,
        before cursor: ClientConversationListCursor?,
        limit: Int
    ) async throws -> ConversationListPage
    func timelinePage(
        in roomID: String,
        for userID: String,
        before cursor: ConversationTimelineCursor?,
        limit: Int
    ) async throws -> ConversationTimelinePage
}

extension ConversationDataSource {
    func allConversationSummaries(for userID: String, isArchived: Bool) async throws -> [ConversationListItem] {
        var items: [ConversationListItem] = []
        var seen = Set<String>()
        var cursors: [ClientConversationListCursor] = []
        var cursor: ClientConversationListCursor?
        repeat {
            try Task.checkCancellation()
            let page = try await conversationSummaryPage(for: userID, isArchived: isArchived, before: cursor, limit: 100)
            items.append(contentsOf: page.items.filter { seen.insert($0.id).inserted })
            cursor = page.nextCursor
            if let cursor {
                guard !cursors.contains(cursor) else { throw ClientProjectionError.invalidMessagePayload }
                cursors.append(cursor)
            }
        } while cursor != nil
        return items
    }

    /// 不支持未读目录的数据源保持列表可用。
    /// 不支持本地投影的数据源按"历史完整"处理。
    func roomLogHistoryIsIncomplete(roomID _: String) async throws -> Bool { false }
    /// 不支持本地投影的数据源无法回答"已经应用到哪"，因此不推进已读线。
    func roomReadCheckpoint(roomID _: String) async throws -> ConversationRoomReadCheckpoint { .unknown }
}

protocol ConversationSendingCapabilityReading: Sendable {
    /// 读取私聊房间当前的发送能力。
    ///
    /// 返回 `nil` 表示尚未投影出服务端裁决，此时输入框保持可用，
    /// 真正的发送命令仍是最终闸门。
    ///
    /// - Parameter roomID: 目标房间标识。
    /// - Returns: 允许发送为 `true`，不允许为 `false`，尚未裁决为 `nil`。
    /// - Throws: 数据源读取失败时抛出。
    func directSendingCapability(in roomID: String) async throws -> Bool?
}

private enum FavoriteReadError: Error { case unavailable }

protocol ConversationFavoritesReading: Sendable {
    func favorite(id: UUID) async throws -> LocalFavorite?
    func favoritePage(before: FavoriteCursor?) async throws -> LocalFavoritePage
    func favoriteChanges() async -> AsyncThrowingStream<Void, any Error>
}

protocol GroupAnnouncementReading: Sendable {
    func groupAnnouncement(in roomID: String) async throws -> ClientGroupAnnouncement?
}

protocol GroupRolePolicyAccessing: Sendable {
    func groupRolePolicyState(in roomID: String) async throws -> ClientGroupRolePolicyState
    func retryGroupRolePolicyRecovery(in roomID: String) async throws -> ClientGroupRolePolicyState
}

/// 消息搜索边界。
///
/// 它与会话数据源把消息投影挡在视图之外的做法一致，
/// 把全文检索与 GRDB 边界挡在 SwiftUI 搜索状态之外。
protocol ConversationMessageSearching: Sendable {
    func searchMessages(_ request: MessageSearchRequest) async throws -> MessageSearchPage
    func searchConversationContext(roomID: RoomID) async throws -> ClientConversationLookupContext?
}

extension ConversationMessageSearching {
    func searchConversationContext(roomID: RoomID) async throws -> ClientConversationLookupContext? { nil }
}

protocol ConversationMessageSearchProgressReading: Sendable {
    func messageSearchIndexProgress() async throws -> MessageSearchIndexProgress
    func messageSearchIndexUpdates() async -> AsyncThrowingStream<MessageSearchIndexSnapshot, any Error>
}

extension ConversationMessageSearchProgressReading {
    func messageSearchIndexUpdates() async -> AsyncThrowingStream<MessageSearchIndexSnapshot, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// 当前打开的混合大群房间的前台专用边界。
///
/// 它不是成员通知通道：只有正在展示该房间的设备会去轮询，
/// 且每个返回的事件都必须先通过本地持久化游标提交，之后才刷新 SwiftUI。
enum ActiveHybridGroupSyncOutcome: Equatable, Sendable {
    case notHybridRoom
    case synchronized(appliedEventCount: Int, hasMore: Bool)
}

enum ActiveHybridGroupSubscriptionOutcome: Equatable, Sendable {
    case notHybridRoom
    case subscribed(highWatermark: UInt64)
}

struct ActiveHybridGroupWake: Equatable, Sendable {
    let roomID: String
    let highWatermark: UInt64
    let liveEvents: [ClientGroupEvent]
    let connectionID: UUID?

    init(
        roomID: String,
        highWatermark: UInt64,
        liveEvents: [ClientGroupEvent] = [],
        connectionID: UUID? = nil
    ) {
        self.roomID = roomID
        self.highWatermark = highWatermark
        self.liveEvents = liveEvents
        self.connectionID = connectionID
    }
}

protocol ActiveHybridGroupSynchronizing: Sendable {
    var usesRuntimeRecoveryClock: Bool { get }
    func synchronizeOnePage(roomID: String) async throws -> ActiveHybridGroupSyncOutcome
    func subscribe(roomID: String) async throws -> ActiveHybridGroupSubscriptionOutcome
    /// 应用一批实时事件。
    ///
    /// 只有当整批实时事件都被原子地投影到紧随其后的持久化游标位置上时才返回 `true`；
    /// 返回 `false` 表示需要走常规游标拉取。
    ///
    /// - Parameter wake: 本次实时唤醒信息。
    /// - Returns: 可以按实时载荷推进时为 `true`。
    /// - Throws: 任务取消或同步实现失败时抛出。
    func applyLiveEvent(_ wake: ActiveHybridGroupWake) async throws -> Bool
    func nextWake() async throws -> ActiveHybridGroupWake
    func unsubscribe(roomID: String) async
}

extension ActiveHybridGroupSynchronizing {
    var usesRuntimeRecoveryClock: Bool { false }
}

@MainActor
@Observable
final class ConversationListStore {
    let viewport = ListViewport()
    enum State: Equatable {
        case loading
        case loaded
        case failed
    }

    private let environment: ConversationFeatureEnvironment
    private let dataSource: any ConversationDataSource
    private let favoritesReader: (any ConversationFavoritesReading)?
    private let messageSearcher: (any ConversationMessageSearching)?
    private let userID: String
    let preferenceActivity: PreferenceActivityStore?
    private let conversationStateChanger: (any ConversationStateChanging)?
    private let directConversationOpener: (any DirectConversationOpening)?
    private let publicIdentityResolver: (any ConversationPublicIdentityResolving)?
    private let groupConversationCreator: (any GroupConversationCreating)?
    private let projectionChangeNotifier: ProjectionChangeNotifier?
    private(set) var listRevision: UInt64 = 0
    private(set) var items: [ConversationListItem] = [] { didSet { listRevision &+= 1 } }
    private(set) var favoriteMessages: [LocalFavorite] = []
    private var favoriteReadRequest: UUID?
    private(set) var isLoadingFavorites = false
    private(set) var favoritesFeedback: String?
    private(set) var favoritesNextCursor: FavoriteCursor?
    /// 当前是否展示归档列表。
    ///
    /// 收件箱与归档是同一份持久化投影上的两个不同视图；
    /// 归档不能仅仅把条目降级到收件箱底部。
    private(set) var isShowingArchived = false
    var visibleItems: [ConversationListItem] {
        items.filter { $0.isArchived == isShowingArchived }
    }
    private(set) var state: State = .loading
    private(set) var directConversationFeedback: String?
    private(set) var directConversationRequests: [DirectRoomPending] = [] { didSet { listRevision &+= 1 } }
    private var discoveredDirectRoomIDs = Set<RoomID>()

    var pendingDirectConversationRequests: [DirectRoomPending] {
        guard !isShowingArchived else { return [] }
        return Self.pendingDirectRequests(directConversationRequests, conversations: items)
    }

    nonisolated static func pendingDirectRequests(_ requests: [DirectRoomPending], conversations: [ConversationListItem]) -> [DirectRoomPending] {
        let existingPeers = Set(conversations.compactMap { $0.kind.directAccountKind != nil ? $0.presentationKey?.userID : nil })
        var seen = existingPeers
        return requests.sorted { $0.work.localSequence > $1.work.localSequence }.filter {
            !$0.work.execution.isTerminal && $0.work.scheduling != .finished && $0.receipt == nil
                && seen.insert($0.command.targetUserID).inserted
        }
    }
    private(set) var groupConversationFeedback: String?
    private(set) var conversationStateFeedback: String?
    private(set) var conversationRefreshFeedback: String?
    private var changingPreferenceRooms = Set<String>()
    private(set) var isOpeningDirectConversation = false
    private(set) var isCreatingGroupConversation = false
    private(set) var pendingGroupConversationOperationID: String?
    private(set) var groupCreationNeedsConfirmation=false
    private var explicitRoomTitles: [String: String] = [:]
    private var explicitRoomKinds: [String: ConversationKind] = [:]
    private var explicitDirectPresentationKeys: [String: ProfileViewLookupKey] = [:]
    private var refreshGeneration = 0

    init(environment: ConversationFeatureEnvironment) {
        self.environment = environment
        dataSource = environment.projections.dataSource
        favoritesReader = environment.projections.dataSource as? any ConversationFavoritesReading
        messageSearcher = environment.projections.messageSearcher
        userID = environment.userID
        conversationStateChanger = environment.messages.stateChanger
        preferenceActivity = (environment.messages.stateChanger as? any PersonalPreferenceManaging).map { PreferenceActivityStore(manager: $0) }
        directConversationOpener = environment.discovery.directConversationOpener
        publicIdentityResolver = environment.discovery.publicIdentityResolver
        groupConversationCreator = environment.groups.conversationCreator
        projectionChangeNotifier = environment.runtime.projectionChangeNotifier
    }

    struct CompletedGroupCreation: Equatable {
        let operationID: String
        let roomID: String
    }
    private(set) var completedGroupCreation: CompletedGroupCreation?
    private(set) var activeGroupCreationOperationID: String?
    @ObservationIgnored private var activeGroupCreationTitle: String?

    @ObservationIgnored private var cachedGroupDirectoryStore: GroupDirectoryStore?

    func prepareGroupConversation(_ item: ClientGroupDirectoryItem) {
        explicitRoomTitles[item.roomID.rawValue] = item.title
        explicitRoomKinds[item.roomID.rawValue] = .group
    }

    func makeGroupDirectoryStore() -> GroupDirectoryStore {
        if let cachedGroupDirectoryStore { return cachedGroupDirectoryStore }
        let directory = GroupDirectoryStore(reader: dataSource as? any GroupDirectoryReading, notifier: projectionChangeNotifier)
        cachedGroupDirectoryStore = directory
        return directory
    }

    func createGroupConversation(title: String, memberHandlesText: String) async -> String? {
        let handles = memberHandlesText
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            groupConversationFeedback = "请输入群名称。"
            return nil
        }
        guard let canonicalHandles = try? handles.map({ try PublicHandle($0).rawValue }) else {
            groupConversationFeedback = "成员公开 ID 格式不正确。"
            return nil
        }
        guard Set(canonicalHandles).count == canonicalHandles.count else {
            groupConversationFeedback = "成员公开 ID 不能重复。"
            return nil
        }
        guard let groupConversationCreator else {
            groupConversationFeedback = "实时网关尚未可用，无法创建群聊。"
            return nil
        }
        guard !isCreatingGroupConversation else { return nil }
        guard activeGroupCreationOperationID == nil, pendingGroupConversationOperationID == nil else {
            groupConversationFeedback = "已有建群请求正在处理，请等待原请求完成或取消。"
            return nil
        }
        completedGroupCreation = nil
        activeGroupCreationTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        isCreatingGroupConversation = true
        defer { isCreatingGroupConversation = false }
        do {
            let members: [String]
            if handles.isEmpty {
                members = []
            } else if let publicIdentityResolver {
                members = try await resolveGroupMemberHandles(
                    handles,
                    resolver: publicIdentityResolver,
                    maximumConcurrency: 8
                )
            } else {
                groupConversationFeedback = "身份目录暂不可用，无法解析成员公开 ID。"
                return nil
            }
            try Task.checkCancellation()
            let outcome = try await groupConversationCreator.createConversation(title: title, initialMemberUserIDs: members)
            try Task.checkCancellation()
            switch outcome {
            case .created(let roomID):
                activeGroupCreationOperationID = nil
                pendingGroupConversationOperationID = nil
                explicitRoomTitles[roomID] = title.trimmingCharacters(in: .whitespacesAndNewlines)
                explicitRoomKinds[roomID] = .group
                groupConversationFeedback = nil
                return roomID
            case .queuedForRetry(let operationID):
                activeGroupCreationOperationID = operationID
                pendingGroupConversationOperationID = operationID
                groupConversationFeedback = "建群请求已安全保存；取消结果由服务器确认。"
                await restoreDurableGroupCreationStatusIfNeeded()
                if let completedGroupCreation, completedGroupCreation.operationID == operationID {
                    return completedGroupCreation.roomID
                }
                return nil
            case .rejected(let code):
                activeGroupCreationOperationID = nil
                pendingGroupConversationOperationID = nil
                groupConversationFeedback = "无法创建群聊（\(code)）。"
                return nil
            }
        } catch is CancellationError {
            return nil
        } catch {
            groupConversationFeedback = "无法保存建群请求。"
            return nil
        }
    }

    private func resolveGroupMemberHandles(
        _ handles: [String],
        resolver: any ConversationPublicIdentityResolving,
        maximumConcurrency: Int
    ) async throws -> [String] {
        precondition(maximumConcurrency > 0)
        var resolved = Array<String?>(repeating: nil, count: handles.count)
        return try await withThrowingTaskGroup(of: (Int, String).self) { group in
            var nextIndex = 0
            let initialCount = min(maximumConcurrency, handles.count)
            for index in 0..<initialCount {
                let handle = handles[index]
                group.addTask {
                    let identity = try await resolver.resolve(handle: handle)
                    return (index, identity.userID.rawValue)
                }
                nextIndex += 1
            }
            while let (index, userID) = try await group.next() {
                resolved[index] = userID
                if nextIndex < handles.count {
                    let index = nextIndex
                    let handle = handles[index]
                    group.addTask {
                        let identity = try await resolver.resolve(handle: handle)
                        return (index, identity.userID.rawValue)
                    }
                    nextIndex += 1
                }
            }
            guard resolved.allSatisfy({ $0 != nil }) else { throw CancellationError() }
            return resolved.compactMap { $0 }
        }
    }

    func observeGroupCreation() async {
        guard let creator=groupConversationCreator as? any GroupCreationRecovering else { return }
        do {
            for try await _ in await creator.creationUpdates() {
                try Task.checkCancellation()
                await restoreDurableGroupCreationStatusIfNeeded()
            }
        } catch is CancellationError {} catch { groupConversationFeedback="建群状态暂不可读，已保存的请求仍会保留。" }
    }
    func resumePendingGroupCreation() async {
        guard let operationID=pendingGroupConversationOperationID,let creator=groupConversationCreator as? any GroupCreationRecovering else { return }
        do { try await creator.resumeCreation(operationID:operationID) }
        catch { groupConversationFeedback="暂时无法继续核对建群结果。" }
    }
    func cancelPendingGroupConversationCreation() async {
        guard let operationID = pendingGroupConversationOperationID else { return }
        guard let groupConversationCreator else {
            groupConversationFeedback = "无法取消已保存的建群请求，请恢复连接后重试。"
            return
        }
        do {
            switch try await groupConversationCreator.cancelConversationCreation(operationID: operationID) {
            case .cancelled:
                activeGroupCreationOperationID = nil
                pendingGroupConversationOperationID = nil
                groupConversationFeedback = "建群请求已取消。"
            case .queuedForRetry:
                pendingGroupConversationOperationID = nil
                groupConversationFeedback = "正在核对取消结果；若创建已开始，将继续确认原结果。"
            case .finalizationAlreadyStarted:
                pendingGroupConversationOperationID = nil
                groupConversationFeedback = "群聊已进入创建阶段，无法取消；完成后会显示在会话列表。"
            }
        } catch {
            groupConversationFeedback = "无法取消建群请求，请稍后重试。"
        }
    }

    func refresh(resetWindow: Bool = false) async {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let archived = isShowingArchived
        conversationRefreshFeedback = nil
        if resetWindow { items = []; viewport.reset() }
        if state != .loaded || resetWindow { state = .loading }
        do {
            await recoverDiscoveredDirectConversations()
            try Task.checkCancellation()
            let refreshed = try await dataSource.allConversationSummaries(for: userID, isArchived: archived)
            try Task.checkCancellation()
            guard generation == refreshGeneration, archived == isShowingArchived else { return }
            // Resolve against the latest viewport after the asynchronous read.
            let anchor = viewport.anchorID
            let ids = Set(refreshed.map(\.id))
            let oldIndex = anchor.flatMap { id in items.firstIndex { $0.id == id } }
            let restoration = anchor.flatMap { ids.contains($0) ? $0 : nil }
                ?? oldIndex.flatMap { index in refreshed.isEmpty ? nil : refreshed[min(index, refreshed.count - 1)].id }
            items = refreshed
            ProjectionVisibilityScope.conversationCommit?.didPublishSnapshot()
            viewport.reconcile(ids: items.map(\.id))
            viewport.restore(to: restoration)
            state = .loaded
            await restoreDurableGroupCreationStatusIfNeeded()
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, generation == refreshGeneration else { return }
            state = items.isEmpty ? .failed : .loaded
            if !items.isEmpty { conversationRefreshFeedback = "无法刷新会话列表，保留上次读取的内容。" }
        }
    }

    func toggleArchivedConversations() async {
        isShowingArchived.toggle()
        await refresh(resetWindow: true)
    }

    func observeFavorites() async {
        guard let favoritesReader else { favoritesFeedback = "收藏暂不可用。"; return }
        do {
            for try await _ in await favoritesReader.favoriteChanges() {
                try Task.checkCancellation()
                await loadFavorites(pages: max(1, (favoriteMessages.count + 49) / 50))
            }
        } catch is CancellationError { } catch { favoritesFeedback = "无法更新收藏。" }
    }

    func loadFavorites(pages: Int = 1) async {
        guard let favoritesReader else { favoritesFeedback = "收藏暂不可用。"; return }
        let request = UUID()
        favoriteReadRequest = request
        isLoadingFavorites = true
        defer { if favoriteReadRequest == request { isLoadingFavorites = false } }
        do {
            var items = [LocalFavorite]()
            var cursor: FavoriteCursor?
            for _ in 0..<pages {
                let page = try await favoritesReader.favoritePage(before: cursor)
                items += page.items
                cursor = page.next
                if cursor == nil { break }
            }
            try Task.checkCancellation()
            guard favoriteReadRequest == request else { return }
            favoriteMessages = items
            favoritesNextCursor = cursor
            favoritesFeedback = nil
        } catch is CancellationError { } catch { if favoriteReadRequest == request { favoritesFeedback = "无法读取收藏。" } }
    }

    func loadMoreFavorites() async {
        guard favoritesNextCursor != nil else { return }
        await loadFavorites(pages: (favoriteMessages.count + 49) / 50 + 1)
    }

    func favorite(id: UUID) async throws -> LocalFavorite? {
        guard let favoritesReader else { throw FavoriteReadError.unavailable }
        return try await favoritesReader.favorite(id: id)
    }

    func observeFavorite(id: UUID, update: (LocalFavorite?) -> Void) async throws {
        guard let favoritesReader else { throw FavoriteReadError.unavailable }
        for try await _ in await favoritesReader.favoriteChanges() {
            let item = try await favoritesReader.favorite(id: id)
            try Task.checkCancellation()
            update(item)
        }
    }

    @discardableResult
    func deleteFavorite(_ id: UUID) async -> Bool {
        guard let favorites = environment.messages.favoriteSnapshots else { favoritesFeedback = "收藏暂不可用。"; return false }
        do {
            try await favorites.delete(id: id)
            favoriteMessages.removeAll { $0.snapshot.id == id }
            return true
        } catch { favoritesFeedback = "无法移除收藏。"; return false }
    }

    func favoriteFile(_ attachment: FavoriteAttachment, in favoriteID: UUID) async throws -> ConversationMediaFileLease {
        guard let saved = try await favorite(id: favoriteID), saved.state == .saved,
              saved.snapshot.attachments.contains(attachment)
        else { throw MediaFileAccessError.unavailable }
        guard let downloader = environment.media.downloader else { throw MediaFileAccessError.unavailable }
        let file = try await downloader.download(.init(mediaID: attachment.mediaID), message: nil)
        let borrowed = try await file.borrowFile()
        return try await borrowed.forPresentation(fileExtension: UTType(mimeType: attachment.contentType)?.preferredFilenameExtension ?? "bin")
    }

    func displayedConversationState(_ item: ConversationListItem) async -> ConversationListItem {
        guard let manager = conversationStateChanger as? any PersonalPreferenceManaging,
              let desired = try? await manager.desiredPreferenceTarget(.conversation(roomID: .init(item.id), isPinned: item.isPinned, isArchived: item.isArchived, muteUntil: item.muteUntil)),
              case .conversation(_, let pinned, let archived, let mute) = desired else { return item }
        return ConversationListItem(id: item.id, title: item.title, preview: item.preview, lastActivity: item.lastActivity, isOutgoing: item.isOutgoing, kind: item.kind, isPinned: pinned, isArchived: archived, muteUntil: mute, unreadCount: item.unreadCount, presentationKey: item.presentationKey)
    }

    func updateConversationState(_ item: ConversationListItem, isPinned: Bool? = nil, isArchived: Bool? = nil, muteUntil: Date?? = nil) async {
        guard let conversationStateChanger else { conversationStateFeedback = "会话设置暂不可用。"; return }
        guard changingPreferenceRooms.insert(item.id).inserted else { return }
        defer { changingPreferenceRooms.remove(item.id) }
        do {
            var pinned = item.isPinned, archived = item.isArchived, mute = item.muteUntil
            if let manager = conversationStateChanger as? any PersonalPreferenceManaging,
               case .conversation(_, let desiredPinned, let desiredArchived, let desiredMute) = try await manager.desiredPreferenceTarget(.conversation(roomID: .init(item.id), isPinned: pinned, isArchived: archived, muteUntil: mute)) {
                pinned = desiredPinned; archived = desiredArchived; mute = desiredMute
            }
            let outcome = try await conversationStateChanger.setState(
                roomID: item.id,
                isPinned: isPinned ?? pinned,
                isArchived: isArchived ?? archived,
                muteUntil: muteUntil ?? mute
            )
            try Task.checkCancellation()
            switch outcome {
            case .accepted:
                conversationStateFeedback = "会话设置已提交，正在同步。"
                await refresh()
            case .queuedForRetry:
                conversationStateFeedback = "会话设置已安全保存，连接恢复后会重试。"
            case .rejected(let code):
                conversationStateFeedback = "会话设置被拒绝（\(code)）。"
            }
        } catch is CancellationError { return }
        catch { conversationStateFeedback = "无法保存会话设置。" }
    }

    private func restoreDurableGroupCreationStatusIfNeeded() async {
        guard let groupConversationCreator else { return }
        let generation = refreshGeneration
        do {
            let status = try await groupConversationCreator.restoredCreationStatus()
            try Task.checkCancellation()
            guard generation == refreshGeneration else { return }
            groupCreationNeedsConfirmation=false
            switch status {
            case .expired:
                activeGroupCreationOperationID = nil
                pendingGroupConversationOperationID=nil
                groupConversationFeedback="建群请求已过期，未创建群聊。可重新创建。"
            case .needsConfirmation(let operationID):
                activeGroupCreationOperationID = operationID
                pendingGroupConversationOperationID=operationID
                groupCreationNeedsConfirmation=true
                groupConversationFeedback="建群结果待确认，可继续核对原请求。"
            case .created(let roomID):
                explicitRoomKinds[roomID] = .group
                if let title = activeGroupCreationTitle { explicitRoomTitles[roomID] = title }
                activeGroupCreationTitle = nil
                if let operationID = activeGroupCreationOperationID {
                    completedGroupCreation = .init(operationID: operationID, roomID: roomID)
                }
                activeGroupCreationOperationID = nil
                pendingGroupConversationOperationID=nil
                groupConversationFeedback="群聊已创建，可从群组或会话列表打开。"
            case .queuedForRetry(let operationID):
                activeGroupCreationOperationID = operationID
                pendingGroupConversationOperationID = operationID
                groupConversationFeedback = "建群请求已安全保存；取消结果由服务器确认。"
            case .cancelling(let operationID):
                activeGroupCreationOperationID = operationID
                pendingGroupConversationOperationID = nil
                groupConversationFeedback = "正在核对取消结果；若创建已开始，将继续确认原结果。"
            case .finalizing(let operationID):
                activeGroupCreationOperationID = operationID
                pendingGroupConversationOperationID = nil
                groupConversationFeedback = "群聊已进入创建阶段，无法取消；完成后会显示在会话列表。"
            case .cancelled:
                activeGroupCreationOperationID = nil
                pendingGroupConversationOperationID = nil
                groupConversationFeedback = "建群请求已取消。"
            case .rejected(let code):
                activeGroupCreationOperationID = nil
                pendingGroupConversationOperationID = nil
                groupConversationFeedback = "无法创建群聊（\(code)）。"
            case nil:
                break
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == refreshGeneration else { return }
            // Conversation data already loaded successfully. Do not replace it
            // with a misleading bootstrap error just because status recovery
            // was temporarily unavailable.
        }
    }

    func detailStore(
        for roomID: String,
        initialDraft: String? = nil,
        initialMentionHandles: String? = nil
    ) -> ConversationDetailStore {
        let item = items.first(where: { $0.id == roomID })
        let title = explicitRoomTitles[roomID] ?? item?.title ?? "会话"
        let kind = explicitRoomKinds[roomID] ?? item?.kind ?? .unknown
        let forwardTargets = items
            .filter { $0.id != roomID }
            .map { ConversationForwardTarget(roomID: $0.id, label: .init(item: $0)) }
        return .init(
            environment: environment,
            context: .init(
                roomID: roomID,
                title: title,
                kind: kind,
                forwardTargets: forwardTargets,
                initialDraft: initialDraft,
                initialMentionHandles: initialMentionHandles,
                presentationKey: explicitDirectPresentationKeys[roomID] ?? item?.presentationKey
            )
        )
    }

    func messageSearchStore() -> ConversationSearchStore? {
        guard let messageSearcher else { return nil }
        return .init(searcher: messageSearcher, actorUserID: try? .init(userID))
    }

    func observeProjectionChanges() async {
        guard let projectionChangeNotifier else {
            await refresh()
            return
        }
        await ProjectionRefreshObserver.run(await projectionChangeNotifier.updates(scopes: .conversations)) { [self] in
            await refresh()
        }
    }

    func observeDirectConversationRequests() async {
        guard let opener=directConversationOpener as? any DirectConversationRecovering else { return }
        do {
            for try await requests in await opener.service.updates() {
                try Task.checkCancellation()
                await updateDirectConversationRequests(requests)
            }
        } catch is CancellationError { return }
        catch { directConversationFeedback="无法读取已保存的私聊请求。" }
    }

    func updateDirectConversationRequests(_ requests: [DirectRoomPending]) async {
        directConversationRequests = requests
        await refresh()
    }

    private func recoverDiscoveredDirectConversations() async {
        guard let source = dataSource as? any DiscoveredConversationRefreshing else { return }
        let known = Set(items.compactMap { try? RoomID($0.id) })
        let opened = Set(directConversationRequests.compactMap { request -> RoomID? in
            guard case .opened(let room, _)? = request.receipt?.outcome else { return nil }
            return room
        })
        let missing = opened.subtracting(known).subtracting(discoveredDirectRoomIDs)
        guard !missing.isEmpty else { return }
        discoveredDirectRoomIDs.formUnion(missing)
        do {
            // Receipts identify rooms to query; only a fresh authorized server
            // observation may restore them to the durable conversation list.
            try await source.refreshDiscoveredConversations(roomIDs: Array(missing))
        } catch {
            discoveredDirectRoomIDs.subtract(missing)
        }
    }

    func resumeDirectConversationRequest(_ request:DirectRoomPending) async {
        guard let opener=directConversationOpener as? any DirectConversationRecovering else { return }
        do { try await opener.service.resume(id:request.work.id) }
        catch is CancellationError { return }
        catch { directConversationFeedback="暂时无法继续核对私聊请求。" }
    }

    nonisolated static func directConversationRequestStatus(_ request:DirectRoomPending) -> String {
        if let receipt=request.receipt {
            switch receipt.outcome {
            case .opened:return "会话已就绪"
            case .closed:return "请求已关闭，未创建会话"
            case .rejected(.firstSubmissionExpired):return "请求已过期，可重新发起"
            case .rejected:return "当前无法创建会话"
            }
        }
        switch request.work.execution {
        case .expiredUnsubmitted:return "请求已过期，未提交"
        case .cancelledLocally:return "请求已取消，未提交"
        default:break
        }
        switch request.work.scheduling {
        case .needsAttention:return "需要继续核对结果"
        case .waitingForNetwork:return "等待网络恢复"
        case .waitingForAuthentication:return "等待登录恢复"
        case .suspended:return "请求已暂停"
        default:return "请求已保存，正在处理"
        }
    }

    func openDirectConversation(handle: String) async -> String? {
        let target = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            directConversationFeedback = "请输入对方的公开 ID。"
            return nil
        }
        guard directConversationOpener != nil else {
            directConversationFeedback = "实时网关尚未可用，无法新建会话。"
            return nil
        }
        guard let publicIdentityResolver else {
            directConversationFeedback = "身份目录暂不可用，无法创建会话。"
            return nil
        }
        guard !isOpeningDirectConversation else { return nil }
        isOpeningDirectConversation = true
        defer { isOpeningDirectConversation = false }
        do {
            let identity = try await publicIdentityResolver.resolve(handle: target)
            try Task.checkCancellation()
            return await resolveDirectConversation(with: identity)
        } catch is CancellationError {
            return nil
        } catch {
            directConversationFeedback = "无法查找用户，请检查公开 ID 和网络连接。"
            return nil
        }
    }

    func openLocalFirstDirectConversation(handle: String) async -> ConversationDestination? {
        let handle = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !handle.isEmpty, !isOpeningDirectConversation, let publicIdentityResolver else { return nil }
        isOpeningDirectConversation = true
        defer { isOpeningDirectConversation = false }
        do {
            // An unknown public handle still needs identity lookup. Once the
            // identity is known, opening the chat never waits for room creation.
            let identity = try await publicIdentityResolver.resolve(handle: handle)
            try Task.checkCancellation()
            isOpeningDirectConversation = false
            return await openLocalFirstDirectConversation(with: identity)
        } catch is CancellationError { return nil }
        catch { directConversationFeedback = "无法查找用户，请检查公开 ID 和网络连接。"; return nil }
    }

    private var localDirectIdentities: [UUID: PublicIdentity] = [:]

    func localDirectIdentity(for operationID: UUID) -> PublicIdentity? {
        localDirectIdentities[operationID] ?? directConversationRequests.first { $0.work.id == operationID }?.publicIdentity
    }

    /// Opening a known contact depends only on a local durable enqueue.
    /// Server room discovery and message delivery continue in the account runtime.
    func openLocalFirstDirectConversation(with identity: PublicIdentity) async -> ConversationDestination? {
        guard !isOpeningDirectConversation, identity.userID.rawValue != userID else { return nil }
        if items.contains(where: { $0.kind.directAccountKind != nil && $0.presentationKey?.userID == identity.userID }) {
            return await openDirectConversation(with: identity).map { .room(.init(roomID: $0)) }
        }
        guard let recovering = directConversationOpener as? any DirectConversationRecovering else {
            return await openDirectConversation(with: identity).map { .room(.init(roomID: $0)) }
        }
        isOpeningDirectConversation = true
        defer { isOpeningDirectConversation = false }
        do {
            if let room = try await recovering.service.existingLocalRoom(with: identity.userID) {
                try Task.checkCancellation()
                registerLocalDirectRoom(room.rawValue, identity: identity)
                directConversationFeedback = nil
                return .init(roomID: room.rawValue)
            }
            let id = try await recovering.service.enqueue(publicIdentity: identity)
            try Task.checkCancellation()
            localDirectIdentities[id] = identity
            directConversationFeedback = nil
            return .localDirect(.init(operationID: id))
        } catch is CancellationError { return nil }
        catch { directConversationFeedback = "无法保存本地会话，请重试。"; return nil }
    }

    func registerLocalDirectRoom(_ roomID: String, identity: PublicIdentity) {
        explicitRoomTitles[roomID] = identity.displayName
        explicitRoomKinds[roomID] = .direct(accountKind: identity.accountKind)
        explicitDirectPresentationKeys[roomID] = .init(userID: identity.userID, context: .directConversation)
    }

    var localDirectConversationService: DirectConversationService? {
        (directConversationOpener as? any DirectConversationRecovering)?.service
    }

    /// All entry points register the same direct-room metadata before navigation,
    /// including rooms that have not reached the current paginated list yet.
    func openDirectConversation(with identity: PublicIdentity) async -> String? {
        guard !isOpeningDirectConversation else { return nil }
        isOpeningDirectConversation = true
        defer { isOpeningDirectConversation = false }
        return await resolveDirectConversation(with: identity)
    }

    private func resolveDirectConversation(with identity: PublicIdentity) async -> String? {
        guard !Task.isCancelled else { return nil }
        guard identity.userID.rawValue != userID else {
            directConversationFeedback = "不能与自己创建私聊。"
            return nil
        }
        do {
            let roomID: String
            if let existing = items.first(where: {
                $0.kind.directAccountKind != nil && $0.presentationKey?.userID == identity.userID
            }) {
                roomID = existing.id
            } else if let directConversationOpener {
                roomID = try await directConversationOpener.openConversation(with: identity)
            } else {
                directConversationFeedback = "实时网关尚未可用，无法新建会话。"
                return nil
            }
            try Task.checkCancellation()
            guard (try? RoomID(roomID)) != nil else {
                directConversationFeedback = "会话信息无效，请刷新后重试。"
                return nil
            }
            explicitRoomTitles[roomID] = identity.displayName
            explicitRoomKinds[roomID] = .direct(accountKind: identity.accountKind)
            explicitDirectPresentationKeys[roomID] = .init(userID: identity.userID, context: .directConversation)
            directConversationFeedback = nil
            return roomID
        } catch DirectConversationOpeningState.queued {
            directConversationFeedback = "连接暂未完成，请检查网络后重试；原请求会保留，不会重复创建。"
            return nil
        } catch DirectConversationOpeningState.expired {
            directConversationFeedback = "私聊请求已过期，可重新发起。"
            return nil
        } catch DirectConversationOpeningState.rejected {
            directConversationFeedback = "当前无法与对方创建私聊。"
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            directConversationFeedback = "无法创建会话，请检查公开 ID 和网络连接。"
            return nil
        }
    }
}

struct ConversationListView: View {
    private enum NewConversationSheet: String, Identifiable {
        case direct
        case group

        var id: String { rawValue }
    }

    @Environment(\.userInteractionContext) private var userContext
    @Bindable var store: ConversationListStore
    let localE2EConversationLaunchFixture: LiveLocalAccountE2EConversationLaunchFixture?
    private let accountMenu: ConversationAccountMenu?
    private let rootNavigation: RootNavigationStore
    @State private var newConversationSheet: NewConversationSheet?
    @State private var conversationAfterSheetDismissal: ConversationDestination?
    @State private var directTargetUserID: String
    @State private var groupTitle = ""
    @State private var groupMemberUserIDs = ""
    @State private var directSubmissionTask: Task<Void, Never>?
    @State private var messageSearchStore: ConversationSearchStore?
    @State private var isPresentingMessageSearch = false
    @State private var isPresentingPreferenceActivity = false
    @State private var isPresentingFavorites = false
    @State private var conversationQuery = ""

    init(
        store: ConversationListStore,
        localE2EConversationLaunchFixture: LiveLocalAccountE2EConversationLaunchFixture? = nil,
        accountMenu: ConversationAccountMenu? = nil,
        rootNavigation: RootNavigationStore? = nil
    ) {
        self.store = store
        self.localE2EConversationLaunchFixture = localE2EConversationLaunchFixture
        self.accountMenu = accountMenu
        self.rootNavigation = rootNavigation ?? RootNavigationStore()
        _directTargetUserID = State(
            initialValue: localE2EConversationLaunchFixture?.directTargetHandle ?? ""
        )
        _groupTitle = State(
            initialValue: localE2EConversationLaunchFixture?.initialGroupTitle ?? ""
        )
        _groupMemberUserIDs = State(
            initialValue: localE2EConversationLaunchFixture?.initialGroupMemberHandles ?? ""
        )
    }

    var body: some View {
        Group {
            Group {
                switch store.state {
                case .loading:
                    ProgressView("正在加载会话…")
                case .failed:
                    VStack(spacing: 12) {
                        ContentUnavailableView("无法读取本地会话", systemImage: "exclamationmark.triangle")
                        Button("重试") { Task { await store.refresh() } }
                    }
                case .loaded:
                    ConversationSnapshotList(store: store, query: conversationQuery, navigation: rootNavigation)
                        .id(ObjectIdentifier(store))
                }
            }
            .navigationTitle(store.isShowingArchived ? "隐藏的聊天" : "消息")
            .navigationBarTitleDisplayMode(.inline)
            .pageSurface()
            .safeAreaInset(edge: .top) {
                SearchField(title: "搜索会话", text: $conversationQuery,
                    identifier: "im.conversation.summary-search", clearLabel: "清除会话搜索")
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 4) {
                if let feedback = store.conversationRefreshFeedback {
                    Text(feedback).font(.footnote).foregroundStyle(.secondary).padding(.horizontal).padding(.vertical, 6).accessibilityIdentifier("im.conversation.refresh-feedback")
                }
                if let feedback = store.conversationStateFeedback {
                    Text(feedback).font(.footnote).foregroundStyle(.secondary).padding(.horizontal).padding(.vertical, 6).accessibilityIdentifier("im.conversation.state-feedback")
                }
                }
            }
            .onChange(of: rootNavigation.conversationAction) { _, action in
                guard let action else { return }
                rootNavigation.conversationAction = nil
                switch action {
                case .newDirect: newConversationSheet = .direct
                case .newGroup: newConversationSheet = .group
                case .search:
                    messageSearchStore = store.messageSearchStore()
                    isPresentingMessageSearch = messageSearchStore != nil
                case .favorites: isPresentingFavorites = true
                case .preferences: isPresentingPreferenceActivity = true
                }
            }
            .sheet(isPresented: $isPresentingPreferenceActivity, onDismiss: openConversationAfterSheetDismissal) {
                if let activity = store.preferenceActivity {
                    PreferenceActivityView(store: activity, roomTitles: Dictionary(store.items.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })) { roomID in
                        conversationAfterSheetDismissal = .init(roomID: roomID)
                        isPresentingPreferenceActivity = false
                    }
                }
            }
            .sheet(isPresented: $isPresentingFavorites) { FavoriteMessagesSheet(store: store) }
            .task { await store.observeDirectConversationRequests() }
            .task { await store.observeProjectionChanges() }
            .sheet(isPresented: $isPresentingMessageSearch, onDismiss: {
                openConversationAfterSheetDismissal()
                messageSearchStore = nil
            }) {
                if let messageSearchStore {
                    NavigationStack {
                        MessageSearchView(store: messageSearchStore) { hit in
                            conversationAfterSheetDismissal = .init(roomID: hit.roomID.rawValue, messageID: hit.messageID.rawValue)
                            isPresentingMessageSearch = false
                        }
                    }
                }
            }
            .sheet(item: $newConversationSheet, onDismiss: openConversationAfterSheetDismissal) { sheet in
                switch sheet {
                case .direct:
                NavigationStack {
                    Form {
                        Section("对方公开 ID") {
                            TextField("@handle", text: $directTargetUserID)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .disabled(store.isOpeningDirectConversation)
                                .accessibilityIdentifier("im.conversation.direct-target")
                        }
                        if let feedback = store.directConversationFeedback {
                            Text(feedback)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .groupedPageSurface()
                    .navigationTitle("新建私聊")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { newConversationSheet = nil }
                                .accessibilityIdentifier("im.conversation.direct-cancel")
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("开始") {
                                guard directSubmissionTask == nil else { return }
                                let target = directTargetUserID
                                directSubmissionTask = Task {
                                    if let destination = await store.openLocalFirstDirectConversation(handle: target), !Task.isCancelled {
                                        directSubmissionTask = nil
                                        directTargetUserID = ""
                                        if case .room(let route) = destination { rootNavigation.fixtureRoomID = route.roomID }
                                        conversationAfterSheetDismissal = destination
                                        newConversationSheet = nil
                                    } else if !Task.isCancelled {
                                        directSubmissionTask = nil
                                    }
                                }
                            }
                            .disabled(
                                directTargetUserID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || store.isOpeningDirectConversation
                            )
                            .accessibilityIdentifier("im.conversation.direct-submit")
                        }
                    }
                    .onDisappear {
                        directSubmissionTask?.cancel()
                        directSubmissionTask = nil
                    }
                }
                case .group:
                    GroupCreationSheet(store: store, groupTitle: $groupTitle, groupMemberUserIDs: $groupMemberUserIDs) { roomID in
                        rootNavigation.fixtureRoomID = roomID
                        conversationAfterSheetDismissal = .init(roomID: roomID)
                    }
                }
            }
        }
    }

    private func openConversationAfterSheetDismissal() {
        guard let route = conversationAfterSheetDismissal else { return }
        conversationAfterSheetDismissal = nil
        rootNavigation.showConversation(route)
    }
}

extension AccountKind {
    var badgeTitle: String? {
        switch self {
        case .regular: nil
        case .system: "系统"
        case .customerSupport: "客服"
        }
    }
}

struct ConversationAccountMenu: View {
    let canOpenPublicIdentity: Bool
    let canOpenDeviceSessions: Bool
    let openPublicIdentity: @MainActor () -> Void
    let openDeviceSessions: @MainActor () -> Void
    let openPrivacySettings: @MainActor () -> Void
    let openAccountSecurity: @MainActor () -> Void
    let signOut: @MainActor () -> Void

    var body: some View {
        Menu {
            if canOpenPublicIdentity {
                Button("我的资料", action: openPublicIdentity)
                    .accessibilityIdentifier("im.identity.open")
            }
            if canOpenDeviceSessions {
                Button("登录设备", action: openDeviceSessions)
                    .accessibilityIdentifier("im.device-sessions.open")
            }
            Button("消息接收设置", action: openPrivacySettings)
                .accessibilityIdentifier("im.privacy.open")
            Button("账号安全", action: openAccountSecurity)
                .accessibilityIdentifier("im.security.open")
            Button("退出登录", role: .destructive, action: signOut)
                .accessibilityIdentifier("im.sign-out")
        } label: {
            Image(systemName: "person.crop.circle")
                .font(.title2)
        }
        .accessibilityLabel("账户和设置")
        .accessibilityHint("打开资料、消息接收设置和退出登录菜单")
        .accessibilityIdentifier("im.account-menu")
    }
}

struct MessageSearchView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: ConversationSearchStore
    let onSelect: (MessageSearchHit) -> Void
    @State private var profilePageID = UUID()

    static func highlightedBody(_ hit: MessageSearchHit) -> AttributedString {
        let text = hit.text
        guard let first = hit.matchRanges.first, let match = Range(first, in: text) else {
            return AttributedString(text)
        }
        // 搜索列表只展示两行。保留命中前少量同一行上下文，让长消息末尾也能直接定位。
        let contextStart = text.index(match.lowerBound, offsetBy: -12, limitedBy: text.startIndex) ?? text.startIndex
        let preceding = text[contextStart..<match.lowerBound]
        let start = preceding.lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? contextStart
        let end = text.index(match.lowerBound, offsetBy: MessageSearchRequest.previewCharacterCount, limitedBy: text.endIndex) ?? text.endIndex
        let window = NSRange(start..<end, in: text)
        let excerpt = String(text[start..<end])
        var result = AttributedString(excerpt)
        for range in hit.matchRanges {
            let overlap = NSIntersectionRange(window, range)
            guard overlap.length > 0 else { continue }
            let local = NSRange(location: overlap.location - window.location, length: overlap.length)
            if let characters = Range(local, in: excerpt), let displayRange = Range(characters, in: result) {
                result[displayRange].inlinePresentationIntent = .stronglyEmphasized
            }
        }
        if start != text.startIndex { result = AttributedString("…") + result }
        if end != text.endIndex { result += AttributedString("…") }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Picker("内容类型", selection: $store.contentFilter) {
                    Text("全部文字").tag(MessageSearchContentFilter.all)
                    Text("所有媒体").tag(MessageSearchContentFilter.media)
                    Text("图片").tag(MessageSearchContentFilter.image)
                    Text("视频").tag(MessageSearchContentFilter.video)
                    Text("文件").tag(MessageSearchContentFilter.file)
                    Text("音频").tag(MessageSearchContentFilter.audio)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("im.message.search.content-filter")
                if store.senderFilter != nil {
                    HStack {
                        Text("已按成员筛选")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let key = store.senderPresentationKey { AuthorizedProfileNameView(key: key, placeholder: "选定成员").font(.footnote) }
                        else { Text("选定成员").font(.footnote) }
                        Spacer()
                        Button("清除") { store.clearSenderFilter() }
                            .accessibilityLabel("清除成员筛选")
                            .accessibilityIdentifier("im.message.search.clear-sender-filter")
                    }
                    .accessibilityElement(children: .contain)
                }
            }
            .padding()
            switch store.state {
            case .idle:
                ContentUnavailableView(
                    "搜索本地消息",
                    systemImage: "magnifyingglass",
                    description: Text("输入文本，或选择媒体类别浏览对应消息。")
                )
            case .indexing:
                ContentUnavailableView(
                    "正在建立搜索索引",
                    systemImage: "magnifyingglass.circle",
                    description: Text("完成后即可搜索历史消息。")
                )
            case .loading:
                Spacer()
                ProgressView("正在搜索…")
                Spacer()
            case .failed:
                ContentUnavailableView(
                    "无法搜索本地消息",
                    systemImage: "exclamationmark.triangle",
                    description: Text("请稍后重试。")
                )
            case .loaded:
                List {
                    if store.isCatchingUp {
                        Label("搜索索引正在追赶最新消息，最新内容可能暂未显示。", systemImage: "clock.arrow.circlepath")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("im.message.search.catching-up")
                    }
                    if store.hits.isEmpty {
                        ContentUnavailableView("没有匹配消息", systemImage: "text.magnifyingglass")
                    } else {
                        ForEach(store.hits) { hit in
                            Button {
                                onSelect(hit)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(Self.highlightedBody(hit))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Text(hit.createdAt, format: .dateTime.year().month().day().hour().minute())
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityLabel(hit.text)
                            .accessibilityHint("打开这条消息所在的会话")
                            .accessibilityIdentifier("im.message.search.result.\(hit.messageID.rawValue)")
                            .contextMenu {
                                if store.senderFilter != hit.senderUserID {
                                    Button("只看此成员的消息", systemImage: "person.fill") {
                                        store.filterToSender(hit.senderUserID, in: hit.roomID)
                                    }
                                    .accessibilityIdentifier("im.message.search.filter-sender.\(hit.senderUserID.rawValue)")
                                }
                            }
                        }
                        if let failure = store.paginationFailure {
                            Label(failure == .invalidContinuation
                                  ? "后续结果暂不可用，请重新搜索。"
                                  : "未能加载更多，已保留当前结果。", systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("im.message.search.pagination-error")
                            if failure == .invalidContinuation {
                                Button("重新搜索") { Task { await store.search() } }
                                    .accessibilityIdentifier("im.message.search.restart")
                            }
                        }
                        if store.canLoadMore {
                            Button("继续加载") { Task { await store.loadMore() } }
                                .disabled(store.isLoadingMore)
                                .accessibilityIdentifier("im.message.search.load-more")
                        }
                    }
                }
                .accessibilityIdentifier("im.message.search.results")
            }
        }
        .navigationTitle("搜索消息")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) {
            SearchField(title: "搜索消息", text: $store.query, identifier: "im.message.search.query",
                hint: "支持单个字符和连续文本搜索；选择媒体类别后可不输入文本")
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
        }
        .task { await store.observeIndexState() }
        .task(id: store.senderContextGeneration) { await store.refreshSenderPresentationContext() }
        .task(id: [store.query, store.contentFilter.rawValue, store.senderFilter?.rawValue ?? ""].joined(separator: "|")) {
            await store.search()
        }
        .authorPresentationPage(context: .list(profilePageID))
    }
}

struct ConversationDetailView: View {
    private enum Destination: Hashable { case settings }
    private enum PresentedDetailSheet: Identifiable {
        case groupReadReceipts(ConversationMessageItem)
        case edit(ConversationMessageItem)
        case forward
        case copyAttachments(ConversationMessageItem)
        case groupAnnouncement

        var id: String {
            switch self {
            case .groupReadReceipts(let message):
                "groupReadReceipts-\(message.id)"
            case .edit(let message):
                "edit-\(message.id)"
            case .forward:
                "forward"
            case .copyAttachments(let message):
                "copyAttachments-\(message.id)"
            case .groupAnnouncement:
                "groupAnnouncement"
            }
        }
    }

    @Environment(\.userInteractionContext) private var userContext
    @Environment(\.resourceNavigation) private var resourceNavigation
    @State private var userProfile: UserProfileTarget?
    @State private var peerActions: UserProfileActionStore?
    @State private var store: ConversationDetailStore
    @State private var presentedDetailSheet: PresentedDetailSheet?
    @State private var isPresentingAttachmentImporter = false
    @State private var isPresentingPhotoPicker = false
    @State private var isImportingPhotos = false
    @State private var photoSelectionLimit = 1
    @State private var focusedMessageID: String?
    @State private var showsMentionInput = false
    @State private var followsOwnSend = false
    @State private var latestScrollRequest = 0
    private let groupInvitationStore: GroupInvitationStore?

    init(store: ConversationDetailStore, initiallyFocusedMessageID: String? = nil, groupInvitationStore: GroupInvitationStore? = nil) {
        _store = State(initialValue: store)
        _focusedMessageID = State(initialValue: initiallyFocusedMessageID)
        self.groupInvitationStore = groupInvitationStore
    }

    var body: some View {
        @Bindable var store = store
        @Bindable var groupManagement = store.groupManagement
        Group {
            switch store.state {
            case .loading:
                ProgressView("正在加载消息…")
            case .failed:
                VStack(spacing: 12) {
                    ContentUnavailableView("无法读取本地消息", systemImage: "exclamationmark.triangle")
                    Button("重试") { Task { await store.refresh() } }
                }
            case .loaded:
                VStack(spacing: 0) {
                    if let peerActions, let key = store.presentationKey, peerActions.relationship != nil, peerActions.relationship != .friend {
                        HStack(spacing: 12) {
                            Text(peerActions.relationshipTitle).font(.footnote).foregroundStyle(.secondary)
                            Spacer()
                            Button(peerActions.relationship == .stranger ? "添加好友" : "查看资料") { userProfile = .init(key: key) }
                                .font(.footnote.weight(.semibold))
                                .accessibilityIdentifier("im.chat.relationship-action")
                        }.padding(.horizontal).padding(.vertical, 10)
                            .background(VisualStyle.surface)
                            .accessibilityIdentifier("im.chat.relationship-banner")
                    }
                    if store.readSyncNeedsAttention {
                        HStack {
                            Text("已读状态同步已暂停，本地阅读记录仍保留。")
                                .font(.footnote)
                            Button("继续同步") { Task { await store.resumeReadSync() } }
                                .disabled(store.isResumingReadSync)
                                .accessibilityIdentifier("im.readSync.resume")
                        }.padding()
                    }
                    if store.readSyncArchiveCandidate != nil {
                        VStack(alignment: .leading) {
                            Text("当前无法核对原已读结果。归档仅停止跟踪，不表示成功或失败。")
                                .font(.footnote)
                            Button("归档本次核对") { Task { await store.archiveUnavailableReadSync() } }
                                .disabled(store.isResumingReadSync)
                        }.padding(.horizontal)
                    }
                    if !store.readSyncArchives.isEmpty {
                        DisclosureGroup("已归档的已读核对（\(store.readSyncArchives.count)）") {
                            ForEach(store.readSyncArchives) { archive in
                                VStack(alignment: .leading) {
                                    Text("已读状态暂未同步")

                                    Button("重试同步") {
                                        Task { await store.restoreReadSyncArchive(archive.id) }
                                    }.disabled(store.isResumingReadSync)
                                }.font(.footnote)
                            }
                        }.padding(.horizontal)
                    }
                    if let feedback = store.readSyncFeedback {
                        Text(feedback).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                    }
                    ForEach(store.groupManagement.groupCapabilityPending,id:\.id) { pending in
                        HStack {
                            Text(groupCapabilityTitle(pending.intent.action))
                            if pending.work?.execution == .committed { Text("服务器已确认") }
                            else if pending.work?.execution == .closed { Text("服务器确认未执行") }
                            else if pending.work?.execution == .rejected || pending.work?.execution == .conflicted { Text("未执行，请刷新后重新操作") }
                            else if pending.work?.scheduling == .needsAttention {
                                Text("原操作结果待确认")
                                Button("重试") { Task { await store.groupManagement.continueGroupCapability(pending) } }
                            } else if pending.confirmationRequired {
                                Text("需要重新确认")
                                Button("查看并确认") { Task { await store.groupManagement.prepareGroupCapabilityReconfirmation(pending) } }
                            }
                            else { Text(pending.work==nil ? "正在准备操作" : "正在处理") }
                            if pending.work==nil { Button("取消确认") { Task { await store.groupManagement.discardGroupCapability(pending) } } }
                        }.font(.caption).padding(.horizontal)
                    }
                    ForEach(store.groupManagement.membershipPending,id:\.id) { pending in
                        HStack {
                            Text(pending.intent.action == .add ? "添加成员确认" : "移除成员确认")
                            if pending.work?.execution == .committed { Text("原操作已获服务器确认") }
                            else if pending.work?.execution == .closed { Text("服务器确认未执行") }
                            else if pending.work?.execution == .rejected || pending.work?.execution == .conflicted { Text("未获准执行，请刷新成员状态") }
                            else if pending.work?.scheduling == .needsAttention {
                                Text("原操作结果待确认")
                                Button("重试") { Task { await store.groupManagement.continueMembership(pending) } }
                            } else if pending.confirmationRequired {
                                Text("成员状态已变化，请重新确认")
                                Button("重新确认") { Task { await store.groupManagement.continueMembership(pending) } }
                            } else { Text(pending.work==nil ? "正在准备操作" : "正在处理") }
                            if pending.work==nil { Button("取消确认") { Task { await store.groupManagement.discardMembership(pending) } } }
                        }.font(.caption).padding(.horizontal)
                    }
                    ForEach(store.groupManagement.memberAdministrationPending,id:\.id) { pending in
                        HStack {
                            Text(pending.intent.action == .remove ? "成员移除" : "成员禁言")
                            if pending.work?.execution == .committed { Text("服务器已确认原操作结果") }
                            else if pending.work?.execution == .closed { Text("服务器确认未执行") }
                            else if pending.work?.execution == .rejected || pending.work?.execution == .conflicted { Text("未获准执行，请刷新成员状态") }
                            else if pending.work?.scheduling == .needsAttention {
                                Text("原操作结果待确认")
                                Button("重试") { Task { await store.groupManagement.continueMemberAdministration(pending) } }
                            } else if pending.confirmationRequired {
                                Text("确认窗口已结束或权限需重新核对")
                                Button("重新确认") { Task { await store.groupManagement.continueMemberAdministration(pending) } }
                            } else { Text(pending.work == nil ? "正在准备操作" : "正在处理") }
                            if pending.work==nil { Button("取消确认") { Task { await store.groupManagement.discardMemberAdministration(pending) } } }
                        }.font(.caption).padding(.horizontal)
                    }
                    ForEach(store.groupManagement.messageRemovalPending, id: \.work.id) { pending in
                        VStack(alignment: .leading) {
                            Text(store.groupManagement.messageRemovalStatus(pending)).font(.footnote)
                            if pending.work.scheduling == .needsAttention {
                                Button("继续核对原移除") { Task { await store.groupManagement.resumeMessageRemoval(pending.work.id) } }
                            }
                        }
                    }
                    ForEach(store.forwardPlans,id:\.work.id) { plan in
                        HStack {
                            Text("转发：\(plan.succeeded) 已接受，\(plan.rejected) 拒绝，\(plan.cancelled) 未启动取消，\(plan.unresolved) 待确认")
                            if plan.work.scheduling == .needsAttention {
                                Button("继续确认") { Task { await store.resumeForwardPlan(plan.work.id) } }
                            }
                            if !plan.work.execution.isTerminal && !plan.cancellationRequested {
                                Button("停止剩余") { Task { await store.cancelRemainingForwardPlan(plan.work.id) } }
                            }
                        }.font(.caption).padding(.horizontal).disabled(store.changingForwardPlanID != nil)
                    }
                    if let feedback=store.forwardSyncFeedback { Text(feedback).font(.caption).padding(.horizontal) }
                    ForEach(store.messageMutations, id:\.work.id) { snapshot in
                        if snapshot.work.scheduling == .needsAttention {
                            HStack {
                                Text("消息修改结果仍待确认，原操作已保留。")
                                    .font(.footnote)
                                Button("继续确认") { Task { await store.resumeMessageMutation(snapshot.work.id) } }
                                    .disabled(store.resumingMutationID != nil)
                                    .accessibilityIdentifier("im.messageMutation.resume.\(snapshot.work.id.uuidString)")
                            }.padding()
                        } else if snapshot.work.execution == .conflicted {
                            Text("消息已被更新，修改草稿已保留。请刷新当前消息后重新编辑。")
                                .font(.footnote).padding()
                        } else if snapshot.work.execution == .expiredUnsubmitted {
                            Text("消息修改尚未提交且已超过确认期限，请重新检查当前消息。")
                                .font(.footnote).padding()
                        }
                    }
                    if let feedback=store.mutationSyncFeedback {
                        Text(feedback).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                    }

                    if store.isGroupConversation, let announcement = store.groupManagement.groupAnnouncement, !announcement.body.isEmpty {
                        GroupAnnouncementBanner(announcement: announcement) {
                            presentedDetailSheet = .groupAnnouncement
                        }
                    }
                    conversationTimeline
                }
            }
        }
        .pageSurface()
        .navigationTitle(store.isGroupConversation ? store.title : "会话")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: Destination.self) { destination in
            switch destination {
            case .settings:
                ConversationSettingsView(store: store, groupInvitationStore: groupInvitationStore,
                    focusMessage: { focusedMessageID = $0 })
            }
        }
        .toolbar {
            if let key = store.presentationKey {
                ToolbarItem(placement: .principal) {
                    Button { userProfile = .init(key: key) } label: {
                        HStack(spacing: 8) {
                            AuthorizedAvatarView(key: key, size: 32)
                            VStack(alignment: .leading, spacing: 1) {
                                AuthorizedProfileNameView(key: key).font(.headline).lineLimit(1)
                                headerActivity
                            }
                        }
                    }.buttonStyle(.plain).accessibilityLabel("查看对方资料").accessibilityValue(headerActivityText ?? "").accessibilityIdentifier("im.chat.peer-profile")
                }
            } else if store.isGroupConversation, let room = try? RoomID(store.roomID) {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        AuthorizedGroupAvatarView(roomID: room, size: 32, fallbackTitle: store.title)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(store.title).font(.headline).lineLimit(1)
                            headerActivity
                        }
                    }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar { conversationToolbar }
        .sheet(item: $presentedDetailSheet) { sheet in
            switch sheet {
            case .groupReadReceipts(let message):
                GroupReadReceiptsSheet(store: store.groupReadReceipts, message: message)
            case .edit(let message):
                MessageEditSheet(store: store, message: message)
            case .forward:
                ForwardMessagesSheet(store: store)
            case .copyAttachments(let message):
                CopyAttachmentsSheet(store: store, message: message)
            case .groupAnnouncement:
                GroupAnnouncementSheet(store: store.groupManagement)
            }
        }
        .userProfileSheet(item: $userProfile)
        .task(id: store.presentationKey) {
            guard let key = store.presentationKey else { return }
            peerActions = userContext?.contacts.profileActions(for: key.userID)
            await peerActions?.run()
        }
        .fileImporter(
            isPresented: $isPresentingAttachmentImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task { await store.composer.stageAttachment(from: url) }
        }
        .photoLibraryPicker(isPresented: $isPresentingPhotoPicker, isImporting: $isImportingPhotos,
                              maximumSelectionCount: photoSelectionLimit) { photo in
            await store.composer.stageAttachment(photo: photo)
        }
        .task { _ = await store.composer.restoreDraft() }
        .task { await store.observeProjectionChanges() }
        .task { await store.pollVisibleHybridGroupEvents() }
        .authorPresentationPage(context: store.authorPresentationContext)
        .task(id: store.composer.trackedSendIntentID) { await store.composer.observeSendConfirmation() }
        .task(id: store.composer.pendingResourceSendPage) { await store.observeResourceSends() }
        .task { await store.observeReadSync() }
        .task { await store.observeMessageMutations() }
        .task { await store.groupManagement.observeMessageRemoval() }
        .task {
            await store.groupManagement.loadGroupMembers()
            guard !Task.isCancelled else { return }
            await store.groupManagement.loadGroupRolePolicies()
        }
        .onDisappear { store.groupManagement.endMessageRemovalPage() }
        .task(id: store.groupManagement.messageRemovalProposal?.expires) {
            guard let expires = store.groupManagement.messageRemovalProposal?.expires else { return }
            do { try await Task.sleep(until: expires, clock: .continuous) }
            catch { return }
            if store.groupManagement.messageRemovalProposal?.expires == expires { store.groupManagement.messageRemovalProposal = nil }
        }
        .confirmationDialog("管理移除这条消息？", isPresented: Binding(
            get: { store.groupManagement.messageRemovalProposal != nil },
            set: { if !$0 { store.groupManagement.messageRemovalProposal = nil } }), titleVisibility: .visible, presenting: store.groupManagement.messageRemovalProposal) { proposal in
            Button("移除消息", role: .destructive) {
                Task { await store.groupManagement.confirmMessageRemoval(proposal) }
            }
            Button("取消", role: .cancel) { store.groupManagement.messageRemovalProposal = nil }
        } message: { _ in Text("此操作将对所有成员移除消息。状态或权限变化时，服务器会拒绝原确认。") }

        .confirmationDialog(store.groupManagement.pendingPinBaseline?.isPinned == true ? "取消置顶这条消息？" : "置顶这条消息？", isPresented:Binding(get:{store.groupManagement.pendingPinBaseline != nil},set:{if !$0 {store.groupManagement.pendingPinBaseline=nil}}),titleVisibility:.visible) {
            Button(store.groupManagement.pendingPinBaseline?.isPinned == true ? "取消置顶" : "置顶") { if let baseline=store.groupManagement.pendingPinBaseline { Task { await store.groupManagement.confirmPinInGroup(baseline) } } }
            Button("取消",role:.cancel) { store.groupManagement.pendingPinBaseline=nil }
        }
        .sheet(item:$groupManagement.groupCapabilityReconfirmation) { proposal in
            NavigationStack {
                Form {
                    Section("重新确认群操作") {
                        Text(groupCapabilityTitle(proposal.action))
                        switch proposal.action {
                        case .pin(_,let desired,_): Text(desired ? "将这条消息置顶" : "取消这条消息的置顶")
                        case .announcement(let body,_): Text(body)
                        case .rolePermissions(let role,let permissions,_):
                            Text(role == .admin ? "角色：管理员" : "角色：普通成员")
                            Text(permissions.isEmpty ? "不授予上述群权限" : permissions.map(\.title).sorted().joined(separator:"、"))
                        case .transferOwnership(let target,_):
                            Text("转让群主后，你将成为普通成员。接任成员：")
                            if let key = store.groupManagement.groupPresentationKey(for: target) { AuthorizedProfileNameView(key: key) }
                        case .dissolve: Text("所有成员都将退出群聊，解散后无法恢复。")
                        case .memberRole(_,let role,_): Text(role == .admin ? "将原目标成员设为管理员" : "将原目标成员设为普通成员")
                        }
                        Text("请确认操作内容，提交后将在后台处理。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("确认提交") { Task { await store.groupManagement.confirmGroupCapability(proposal) } }
                    Button("返回",role:.cancel) { store.groupManagement.groupCapabilityReconfirmation=nil }
                }.navigationTitle("确认群操作")
            }
        }
        .task { await store.groupManagement.observeGroupCapabilities() }
        .task { await store.groupManagement.observeMembership() }
        .task { await store.groupManagement.observeMemberAdministration() }
        .task { await store.observeForwardPlans() }
        .task { await store.liveActivity.observe() }
        .task(id: focusedMessageID) {
            guard let focusedMessageID else { return }
            await store.loadTimeline(containing: focusedMessageID)
        }
    }

    private func groupCapabilityTitle(_ action:GroupCapabilityAction) -> String {
        switch action {
        case .pin: "消息置顶"
        case .announcement: "群公告"
        case .rolePermissions: "群权限"
        case .memberRole: "成员角色"
        case .transferOwnership: "群主转让"
        case .dissolve: "解散群聊"
        }
    }

    private var headerActivityText: String? {
        if !store.liveActivity.typingUserIDs.isEmpty {
            if store.isGroupConversation {
                return store.liveActivity.typingUserIDs.count == 1 ? "有人正在输入…" : "多位成员正在输入…"
            }
            return "对方正在输入…"
        }
        guard !store.isGroupConversation, let presence = store.liveActivity.peerPresence else { return nil }
        return presence.isOnline ? "在线" : "离线"
    }

    @ViewBuilder
    private var headerActivity: some View {
        if let text = headerActivityText {
            Text(text)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityLabel(store.isGroupConversation ? "会话状态" : "对方状态")
                .accessibilityValue(text)
                .accessibilityIdentifier(store.liveActivity.typingUserIDs.isEmpty ? "im.conversation.presence" : "im.conversation.typing")
        }
    }

    private var conversationTimeline: some View {
        ChatTimelineScroll(
            snapshot: .init(timeline: store.timeline, pending: store.composer.pendingResourceSends),
            historical: store.isBrowsingHistoricalTimeline, focusedMessageID: $focusedMessageID,
            followsOwnSend: $followsOwnSend, latestRequest: latestScrollRequest,
            canLoadOlder: store.canLoadOlderTimeline && !store.isLoadingOlderTimeline && !store.isReturningToLatestTimeline,
            loadOlder: { await store.loadOlderTimeline() }
        ) {
            VStack(spacing: 8) {
                if store.composer.pendingResourceSendPage > 0 {
                    Button("较新的待处理发送") { store.composer.previousPendingResourceSendPage() }
                }
                if store.composer.hasNextPendingResourceSendPage {
                    Button("查看更多待处理发送") { store.composer.nextPendingResourceSendPage() }
                }
                if store.isHistoryIncomplete {
                    Label("更早的消息已不可用", systemImage: "clock.badge.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .accessibilityLabel("更早的消息已不可用")
                        .accessibilityIdentifier("im.message.history-incomplete")
                }
                if store.canLoadOlderTimeline {
                    Button {
                        Task { await store.loadOlderTimeline() }
                    } label: {
                        Label("加载更早消息", systemImage: "clock.arrow.circlepath")
                            .opacity(store.isLoadingOlderTimeline ? 0 : 1)
                            .overlay {
                                if store.isLoadingOlderTimeline { ProgressView().controlSize(.small) }
                            }
                    }
                    .accessibilityLabel(store.isLoadingOlderTimeline ? "正在加载更早消息" : "加载更早消息")
                    .disabled(store.isLoadingOlderTimeline || store.isReturningToLatestTimeline)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("im.message.load-older")
                }
            }.padding(.horizontal, 16)
        } row: { item in
            Group {
                switch item {
                case .committed(.message(let message, _)):
                    ConversationMessageRow(
                        store: store,
                        message: message,
                        beginEditing: { presentedDetailSheet = .edit(message) },
                        showReadReceipts: { presentedDetailSheet = .groupReadReceipts(message) },
                        beginForward: {
                            store.beginForwardSelection(with: message)
                            presentedDetailSheet = .forward
                        },
                        beginCopyAttachments: { presentedDetailSheet = .copyAttachments(message) }
                    )
                case .committed(.activity(let activity)):
                    ConversationTimelineActivityRow(activity: activity)
                case .pending(let pending):
                    PendingMessageRow(pending: pending,
                        retry: { Task { await store.composer.retryResourceSend(pending.id) } },
                        cancel: { Task { await store.composer.cancelResourceSend(pending.id) } },
                        rememberImage: store.rememberOutgoingPreview,
                        borrowImage: { try await store.composer.borrowPendingImage(jobID: $0) })
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        } composer: {
            floatingComposer
        }
    }

    private var floatingComposer: some View {
        VStack(spacing: 0) {
            if store.isBrowsingHistoricalTimeline && (!store.timeline.isEmpty || !store.composer.pendingResourceSends.isEmpty) {
                Button {
                    Task {
                        await store.returnToLatestTimeline()
                        if !store.isBrowsingHistoricalTimeline {
                            focusedMessageID = nil
                            latestScrollRequest &+= 1
                        }
                    }
                } label: {
                    if store.isReturningToLatestTimeline {
                        ProgressView("正在返回最新消息…")
                    } else {
                        Label("返回最新消息", systemImage: "arrow.down.to.line")
                    }
                }
                .disabled(store.isLoadingOlderTimeline || store.isReturningToLatestTimeline)
                .frame(maxWidth: .infinity)
                .accessibilityHint("重新加载当前会话的最新消息")
                .accessibilityIdentifier("im.message.return-latest")
            }

            if !store.isGroupConversation, store.composer.canSendInDirectConversation == false || store.directAccountKind == .system {
                Text(store.directAccountKind == .system ? "此系统账号仅用于发送通知" : "当前无法向此会话发送消息")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .accessibilityIdentifier("im.message.sending-restricted")
            }
            if let feedback = store.composer.availabilityFeedback {
                Text(feedback).font(.footnote).foregroundStyle(.secondary)
                    .onAppear { announceAccessibilityAnnouncement(feedback) }
                    .onChange(of: feedback) { _, value in announceAccessibilityAnnouncement(value) }
                    .accessibilityIdentifier("im.message.availability-feedback")
            }
            if let sendFeedback = store.composer.sendFeedback {
                Text(sendFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .onAppear { announceAccessibilityAnnouncement(sendFeedback) }
                    .onChange(of: sendFeedback) { _, updatedFeedback in
                        announceAccessibilityAnnouncement(updatedFeedback)
                    }
                    .accessibilityIdentifier("im.message.send-feedback")
            }
            if let messageActionFeedback = store.messageActionFeedback {
                Text(messageActionFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .onAppear { announceAccessibilityAnnouncement(messageActionFeedback) }
                    .onChange(of: messageActionFeedback) { _, updatedFeedback in
                        announceAccessibilityAnnouncement(updatedFeedback)
                    }
                    .accessibilityIdentifier("im.message.action-feedback")
            }
            if let feedback = store.groupManagement.feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .onAppear { announceAccessibilityAnnouncement(feedback) }
                    .onChange(of: feedback) { _, value in announceAccessibilityAnnouncement(value) }
                    .accessibilityIdentifier("im.group.action-feedback")
            }
            messageComposer
        }
    }

    private var messageComposer: some View {
        @Bindable var composer = store.composer
        return MessageComposerPanel {
            if !composer.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(composer.attachments) { attachment in
                            ConversationAttachmentRow(store: composer, attachment: attachment)
                                .frame(width: 240)
                                .padding(8)
                                .background(VisualStyle.surface, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("im.message.attachments")
            }
            if store.isGroupConversation && (showsMentionInput || !composer.mentionHandlesText.isEmpty) {
                ComposerTextInput(
                    text: $composer.mentionHandlesText,
                    placeholder: "提及（@all 或 @handle）",
                    accessibilityLabel: "提及成员",
                    accessibilityHint: "输入 @all 或成员公开 ID，用逗号或换行分隔；最多 20 个"
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(composer.isSending || composer.canSendInDirectConversation == false)
                .accessibilityIdentifier("im.message.mentions")
            }
            if let replyTarget = composer.replyTarget {
                HStack(spacing: 8) {
                    Image(systemName: "arrowshape.turn.up.left.fill")
                    Text("回复：\(replyTarget.text.isEmpty ? "附件" : replyTarget.text)")
                        .lineLimit(1)
                    Spacer()
                    Button("取消") { composer.cancelReply() }
                        .accessibilityIdentifier("im.message.reply.cancel")
                }
                .font(.subheadline)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("im.message.reply.composer")
            }
            MessageComposerBar(
                sendState: composer.isSending ? .saving : (canSendDraft ? .ready : .unavailable),
                sendIdentifier: "im.message.send",
                onSend: sendFromComposer
            ) {
                composerOptions
                ComposerTextInput(
                    text: $composer.draft,
                    placeholder: "发送消息…",
                    accessibilityLabel: "消息内容",
                    accessibilityHint: "输入要发送的消息"
                )
                .disabled(composer.canSendInDirectConversation == false || store.directAccountKind == .system)
                .onChange(of: composer.draft) { _, draft in store.liveActivity.updateTyping(for: draft) }
                .accessibilityIdentifier("im.message.draft")
            }
        }
    }

    private var composerOptions: some View {
        ComposerOptionsButton(
            display: .init(
                canAttach: store.composer.canAddAttachment && store.directAccountKind != .system && !isImportingPhotos,
                isImporting: isImportingPhotos,
                mentionsTitle: store.isGroupConversation ? (showsMentionInput ? "收起提及" : "提及成员") : nil
            )
        ) { action in
            switch action {
            case .photos:
                photoSelectionLimit = MessageCommandLimits.maxMediaAttachments - store.composer.attachments.count
                isPresentingPhotoPicker = true
            case .file:
                isPresentingAttachmentImporter = true
            case .mentions:
                showsMentionInput.toggle()
            }
        }
        .frame(width: 44, height: 44)
    }

    private func sendFromComposer() {
        focusedMessageID = nil
        followsOwnSend = true
        Task {
            await store.sendDraft()
            if !store.composer.draft.isEmpty { followsOwnSend = false }
        }
    }

    private var canSendDraft: Bool {
        !store.composer.isSending
            && store.composer.attachmentImportsInFlight == 0
            && !isImportingPhotos
            && store.directAccountKind != .system
            && store.composer.canSendInDirectConversation != false
            && (!store.composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.composer.attachments.isEmpty)
    }

    @ToolbarContentBuilder
    private var conversationToolbar: some ToolbarContent {
        if store.isSelectingMessagesForForward {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { store.endForwardSelection() }
                    .accessibilityIdentifier("im.message.forward.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("转发 \(store.selectedForwardMessageIDs.count)") { presentedDetailSheet = .forward }
                    .disabled(store.selectedForwardMessageIDs.isEmpty)
                    .accessibilityIdentifier("im.message.forward.selected")
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Group {
                    if resourceNavigation != nil {
                        // Settings must join the same value path as its resource
                        // destinations, so it cannot remain above the pushed page.
                        NavigationLink(value: Destination.settings) { Image(systemName: "ellipsis") }
                    } else {
                        // Standalone previews and the local performance flow own
                        // view-based stacks without a shared resource router.
                        NavigationLink {
                            ConversationSettingsView(store: store, groupInvitationStore: groupInvitationStore,
                                focusMessage: { focusedMessageID = $0 })
                        } label: { Image(systemName: "ellipsis") }
                    }
                }
                .accessibilityLabel("会话设置")
                .accessibilityIdentifier("im.conversation.detail.tools")
            }
        }
    }
}

private struct ConversationAttachmentRow: View {
    @Bindable var store: ConversationComposerStore
    let attachment: ConversationAttachmentItem
    @State private var preview: UIImage?

    var body: some View {
        let removalLabel = "移除附件 " + attachment.displayName
        let removeIdentifier = "im.message.attachment.remove." + attachment.id.uuidString
        HStack(spacing: 8) {
            if let preview {
                Image(uiImage: preview).resizable().scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            } else {
                Image(systemName: attachmentIcon(for: attachment.state))
                    .foregroundStyle(attachmentColor(for: attachment.state))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.displayName)
                    .lineLimit(1)
                Text(attachmentStatusText(for: attachment.state))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("附件 " + attachment.displayName)
            .accessibilityValue(attachmentStatusText(for: attachment.state))
            Spacer()
            Button("移除", role: .destructive) {
                Task { await store.removeAttachment(id: attachment.id) }
            }
            .frame(minWidth: 44, minHeight: 44)
            .disabled(store.isSending)
            .accessibilityLabel(removalLabel)
            .accessibilityIdentifier(removeIdentifier)
        }
        .task(id: attachment.id) {
            guard attachment.attachment.contentType.hasPrefix("image/") else { return }
            do {
                let lease = try await store.borrowAttachment(id: attachment.id)
                let result = await PhotoLibraryImage.preview(at: lease.fileURL)
                await lease.release()
                guard !Task.isCancelled else { return }
                preview = result?.image
            } catch { preview = nil }
        }
    }

    private func attachmentIcon(for state: ConversationAttachmentItem.State) -> String {
        switch state {
        case .staged: "paperclip"
        case .uploading: "arrow.up.circle"
        case .available: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    private func attachmentColor(for state: ConversationAttachmentItem.State) -> Color {
        switch state {
        case .staged: .secondary
        case .uploading: .blue
        case .available: .green
        case .failed: .red
        }
    }

    private func attachmentStatusText(for state: ConversationAttachmentItem.State) -> String {
        switch state {
        case .staged: "已添加，发送时上传"
        case .uploading: "正在上传并等待安全扫描"
        case .available: "已准备发送"
        case .failed: "上传失败，可重试"
        }
    }
}

private struct ConversationTimelineActivityRow: View {
    let activity: ConversationTimelineItem.Activity

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 24)
            .accessibilityLabel("系统提示")
            .accessibilityValue(text)
            .accessibilityIdentifier("im.timeline.activity.\(activity.id)")
    }

    private var text: String {
        switch activity.kind {
        case .directMessageRestricted:
            "当前无法向此会话发送消息"
        case .systemAccountReadOnly:
            "此系统账号仅用于发送通知"
        }
    }
}

private struct ConversationMessageRow: View {
    @State private var userProfile: UserProfileTarget?
    @Bindable var store: ConversationDetailStore
    let message: ConversationMessageItem
    let beginEditing: () -> Void
    let showReadReceipts: () -> Void
    let beginForward: () -> Void
    let beginCopyAttachments: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            if message.isOutgoing { Spacer(minLength: 56) }
            if !message.isOutgoing, let key = store.authorPresentationKey(for: message) {
                Button { userProfile = .init(key: key) } label: {
                    AuthorizedAvatarView(key: key, size: 32)
                        .frame(minWidth: 44, minHeight: 44)
                }.buttonStyle(.plain).accessibilityLabel("查看发送者资料")
                    .accessibilityIdentifier("im.message.author-profile.\(message.id)")
            }
            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 4) {
                if !message.isOutgoing, store.isGroupConversation, let key = store.authorPresentationKey(for: message) {
                    AuthorizedProfileNameView(key: key)
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, 12)
                }
                ConversationMessageBubble(store: store, message: message, beginEditing: beginEditing, showReadReceipts: showReadReceipts, beginForward: beginForward, beginCopyAttachments: beginCopyAttachments)
            }
            if !message.isOutgoing { Spacer(minLength: 44) }
        }

        // Keep the row queryable without letting its identifier overwrite the
        // independently actionable message controls (edit and
        // withdrawal) in SwiftUI's accessibility bridge.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("im.message.row.\(message.id)")
        .contentShape(Rectangle())
        .overlay(alignment: message.isOutgoing ? .topTrailing : .topLeading) {
            if store.isSelectingMessagesForForward && !message.isWithdrawn {
                Image(systemName: store.selectedForForward(message) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(store.selectedForForward(message) ? Color.accentColor : Color.secondary)
                    .font(.title3)
                    .padding(4)
                    .accessibilityHidden(true)
            }
        }
        .onTapGesture {
            if store.isSelectingMessagesForForward { store.toggleForwardSelection(for: message) }
        }
        .userProfileSheet(item: $userProfile)
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            if visible { Task { await store.reportVisibleMessage(message) } }
        }
        // VoiceOver message operations belong to the whole row, whose target
        // includes the complete bubble and surrounding touch area. Attaching
        // them to the bubble lets a one-character Text inherit actionable
        // semantics with an unusably small hit region.
        .modifier(MessageAccessibilityActions(
            canEdit: store.canEditMessage(message),
            canWithdraw: store.canWithdrawMessage(message),
            canUseMessageMenu: !message.isWithdrawn,
            reply: { store.composer.beginReply(to: message) },
            forward: beginForward,
            createFavorite: { Task { await store.createFavorite(message) } },
            edit: beginEditing,
            withdraw: { Task { await store.withdrawMessage(message) } }
        ))
        .accessibilityAction(named: Text(store.selectedForForward(message) ? "取消选择转发消息" : "选择转发消息")) {
            if store.isSelectingMessagesForForward { store.toggleForwardSelection(for: message) }
        }
    }
}

private struct ConversationMessageBubble: View {
    @Bindable var store: ConversationDetailStore
    let message: ConversationMessageItem
    let beginEditing: () -> Void
    let showReadReceipts: () -> Void
    let beginForward: () -> Void
    let beginCopyAttachments: () -> Void

    @ViewBuilder
    private var messageBody: some View {
        switch message.body {
        case .text(let text, let entities):
            if !text.isEmpty {
                ZStack(alignment: message.isOutgoing ? .trailing : .leading) {
                    RichMessageText(text: text, entities: entities)
                        // A withdrawn-message bubble already has a neutral
                        // background. Keep its tombstone readable rather than
                        // using low-contrast secondary text on that surface.
                        .foregroundStyle(message.isOutgoing && !message.isWithdrawn ? Color.white : Color.primary)
                        .accessibilityHidden(true)
                }
                // Do not let a short Text view become the accessible node:
                // the wrapper is the message body and owns a full target.
                .frame(minWidth: 44, minHeight: 44, alignment: message.isOutgoing ? .trailing : .leading)
                .accessibilityElement()
                .accessibilityLabel(text)
                .accessibilityValue(Text(message.createdAt, format: .dateTime.hour().minute()))
                .accessibilityIdentifier("im.message.body.\(message.id)")
            }
        }
    }

    var body: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 5) {
            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 3) {
                if let replyTo = message.replyTo {
                    Label(store.replyPreview(for: replyTo), systemImage: "arrowshape.turn.up.left")
                        .font(.caption)
                        .foregroundStyle(message.isOutgoing && !message.isWithdrawn ? Color.white : Color.secondary)
                        .lineLimit(1)
                        .accessibilityLabel("回复：\(store.replyPreview(for: replyTo))")
                        .accessibilityIdentifier("im.message.reply.reference.\(message.id)")
                }
                messageBody
                if !message.mentions.isEmpty {
                    Text(mentionSummary)
                        .font(.caption)
                        .foregroundStyle(message.isOutgoing && !message.isWithdrawn ? Color.white : Color.secondary)
                        .accessibilityLabel(mentionSummary)
                        .accessibilityIdentifier("im.message.mentions.\(message.id)")
                }
                let links = Array(Set(message.entities.compactMap { entity -> URL? in
                    entity.kind == .link ? entity.linkURL : nil
                }))
                if !links.isEmpty {
                    ForEach(links, id: \.self) { url in
                        SafeLinkPreview(url: url, messageID: message.id)
                    }
                }
                if !message.media.isEmpty {
                    VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 6) {
                        ForEach(Array(message.media.enumerated()), id: \.element.mediaID) { index, media in
                            ConversationMediaAttachmentRow(
                                store: store,
                                message: message,
                                media: media,
                                presentation: message.presentation(for: media),
                                index: index
                            )
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("消息附件")
                    .accessibilityValue(message.text.isEmpty
                        ? attachmentSummary + ", " + message.createdAt.formatted(.dateTime.hour().minute())
                        : attachmentSummary)
                    .accessibilityIdentifier("im.message.attachments.\(message.id)")
                }
            }
            .modifier(MessageBubbleSurface(isOutgoing: message.isOutgoing, isWithdrawn: message.isWithdrawn))
            .contextMenu { messageActions }
            // The message body (or attachment summary) announces this time.
            // Keep one readable message target instead of a second tiny node.
            Text(message.createdAt, format: .dateTime.hour().minute())
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .accessibilityHidden(true)
            if message.isOutgoing && message.isReadByPeer {
                Text("已读")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("对方已读")
                    .accessibilityIdentifier("im.message.read.\(message.id)")
            }
            if message.isForwarded {
                Label("转发的消息", systemImage: "arrowshape.turn.up.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("im.message.forwarded.\(message.id)")
            }
            if store.isGroupConversation && message.isPinnedInGroup {
                Label("已置顶", systemImage: "pin.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("im.group.message.pinned.\(message.id)")
            }
        }
    }

    @ViewBuilder
    private var messageActions: some View {
        if !message.isWithdrawn {
            Button("回复", systemImage: "arrowshape.turn.up.left") { store.composer.beginReply(to: message) }
                .accessibilityIdentifier("im.message.reply.\(message.id)")
        }
        if message.isOutgoing && store.isGroupConversation && !message.isWithdrawn {
            Button("查看已读", systemImage: "checkmark.message") { showReadReceipts() }
                .accessibilityIdentifier("im.message.group-readers.\(message.id)")
        }
        if !message.isWithdrawn {
            Button("转发", systemImage: "arrowshape.turn.up.right") { beginForward() }
                .accessibilityIdentifier("im.message.forward.\(message.id)")
            if !message.media.isEmpty {
                Button("复制附件到会话", systemImage: "doc.on.doc", action: beginCopyAttachments)
            }
        }
        if store.canEditMessage(message) {
            Button("编辑", systemImage: "pencil") { beginEditing() }
                .accessibilityIdentifier("im.message.edit.\(message.id)")
        }
        if store.canWithdrawMessage(message) {
            Button("撤回", systemImage: "arrow.uturn.backward", role: .destructive) {
                Task { await store.withdrawMessage(message) }
            }
            .disabled(!store.canWithdrawMessage(message))
            .accessibilityValue(store.isMessageActionInFlight(message) ? "正在保存消息操作" : "")
            .accessibilityIdentifier("im.message.withdraw.\(message.id)")
        }
        if !message.isWithdrawn {
            Button("收藏", systemImage: "star") { Task { await store.createFavorite(message) } }
            .accessibilityIdentifier("im.message.favorite.\(message.id)")
            if store.groupManagement.canManageMessages && !message.isWithdrawn {
                Button("管理移除消息", systemImage: "trash", role: .destructive) {
                    Task { await store.groupManagement.prepareMessageRemoval(message) }
                }
                .accessibilityIdentifier("im.group.message.remove.\(message.id)")
            }
            if store.isGroupConversation {
                Button(message.isPinnedInGroup ? "取消置顶消息" : "置顶消息", systemImage: message.isPinnedInGroup ? "pin.slash" : "pin") { Task { await store.groupManagement.pinInGroup(message) } }
                    .accessibilityIdentifier("im.group.message.pin.\(message.id)")
            }
        }
    }

    private var attachmentSummary: String {
        let images = message.mediaPresentations.filter { $0.kind == .image || $0.kind == .animatedImage }.count
        let videos = message.mediaPresentations.filter { $0.kind == .video }.count
        let audio = message.mediaPresentations.filter { $0.kind == .audio }.count
        let files = message.media.count - images - videos - audio
        let components = [
            images > 0 ? "\(images) 张图片" : nil,
            videos > 0 ? "\(videos) 个视频" : nil,
            audio > 0 ? "\(audio) 个音频" : nil,
            files > 0 ? "\(files) 个文件" : nil,
        ].compactMap { $0 }
        return components.joined(separator: "、")
    }

    private var mentionSummary: String {
        let userCount = message.mentions.reduce(into: 0) { count, target in
            if case .user = target { count += 1 }
        }
        let includesEveryone = message.mentions.contains(.everyone)
        switch (includesEveryone, userCount) {
        case (true, 0): return "提及所有人"
        case (true, _): return "提及所有人及 \(userCount) 位成员"
        case (false, _): return "提及 \(userCount) 位成员"
        }
    }
}

struct RichMessageText: View {
    let text: String
    let entities: [MessageEntity]

    var body: some View {
        Text(attributedText)
    }

    private var attributedText: AttributedString {
        var value = AttributedString(text)
        for entity in entities {
            let range = NSRange(location: entity.offsetUTF16, length: entity.lengthUTF16)
            guard let stringRange = Range(range, in: text),
                  let attributedRange = Range(stringRange, in: value)
            else { continue }
            switch entity.kind {
            case .bold:
                value[attributedRange].font = .body.bold()
            case .italic:
                value[attributedRange].font = .body.italic()
            case .code, .preformatted:
                value[attributedRange].font = .system(.body, design: .monospaced)
            case .link:
                value[attributedRange].link = entity.linkURL
                value[attributedRange].foregroundColor = .blue
            case .underline, .strikethrough, .spoiler:
                // The canonical entity still synchronizes on platforms where
                // the native text renderer has no matching visual style.
                break
            }
        }
        return value
    }
}

/// 让原本只能长按触发的消息操作也能通过 VoiceOver 转子访问。
///
/// 操作仍然带有条件判断，使当前不可用的动作不会被朗读出来。
private struct MessageAccessibilityActions: ViewModifier {
    let canEdit: Bool
    let canWithdraw: Bool
    let canUseMessageMenu: Bool
    let reply: () -> Void
    let forward: () -> Void
    let createFavorite: () -> Void
    let edit: () -> Void
    let withdraw: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        Group {
            if canEdit && canWithdraw {
                content
                    .accessibilityAction(named: "编辑消息") { edit() }
                    .accessibilityAction(named: "撤回消息") { withdraw() }
            } else if canEdit {
                content.accessibilityAction(named: "编辑消息") { edit() }
            } else if canWithdraw {
                content.accessibilityAction(named: "撤回消息") { withdraw() }
            } else {
                content
            }
        }
        .modifier(MessageMenuAccessibilityActions(
            isAvailable: canUseMessageMenu,
            reply: reply,
            forward: forward,
            createFavorite: createFavorite
        ))
    }
}

private struct MessageMenuAccessibilityActions: ViewModifier {
    let isAvailable: Bool
    let reply: () -> Void
    let forward: () -> Void
    let createFavorite: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isAvailable {
            content
                .accessibilityAction(named: "回复消息") { reply() }
                .accessibilityAction(named: "转发消息") { forward() }
                .accessibilityAction(named: "收藏") { createFavorite() }
        } else {
            content
        }
    }
}

/// 有界的多目标选择器。
///
/// 它刻意只接收会话列表存储提供的紧凑列表快照；
/// 在该页面渲染期间不会去查询或修改房间状态。

private struct ForwardMessagesSheet: View {
    @Bindable var store: ConversationDetailStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTargetRoomIDs: Set<String> = []
    @State private var selectionFeedback: String?
    @State private var profilePageID = UUID()

    var body: some View {
        NavigationStack {
            List {
                Section("已选消息") {
                    Text("\(store.selectedForwardMessageIDs.count) 条消息")
                        .accessibilityIdentifier("im.message.forward.source-count")
                }
                Section("目标会话") {
                    if store.forwardTargets.isEmpty {
                        ContentUnavailableView("没有可用的目标会话", systemImage: "bubble.left.and.bubble.right")
                    } else {
                        ForEach(store.forwardTargets) { target in
                            Button {
                                toggle(target)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: selectedTargetRoomIDs.contains(target.roomID) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selectedTargetRoomIDs.contains(target.roomID) ? Color.accentColor : Color.secondary)
                                    ConversationLabelView(label: target.label)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityValue(selectedTargetRoomIDs.contains(target.roomID) ? "已选择" : "未选择")
                            .accessibilityHint("选择为转发目标")
                            .accessibilityIdentifier("im.message.forward.target.\(target.roomID)")
                        }
                    }
                }
                if let selectionFeedback {
                    Section {
                        Text(selectionFeedback)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("im.message.forward.feedback")
                    }
                }
            }
            .navigationTitle("转发到")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回") { dismiss() }
                        .accessibilityIdentifier("im.message.forward.back")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送") {
                        let targets = Array(selectedTargetRoomIDs)
                        Task {
                            if await store.forwardSelectedMessages(to: targets) { dismiss() }
                        }
                    }
                    .disabled(selectedTargetRoomIDs.isEmpty || store.isForwardingMessages)
                    .accessibilityValue(store.isForwardingMessages ? "正在保存转发操作" : "")
                    .accessibilityIdentifier("im.message.forward.send")
                }
            }
        }
        .authorPresentationPage(context: .list(profilePageID))
    }

    private func toggle(_ target: ConversationForwardTarget) {
        if selectedTargetRoomIDs.contains(target.roomID) {
            selectedTargetRoomIDs.remove(target.roomID)
            selectionFeedback = nil
        } else if selectedTargetRoomIDs.count < ForwardMessagesCommand.maximumTargetRooms {
            selectedTargetRoomIDs.insert(target.roomID)
            selectionFeedback = nil
        } else {
            selectionFeedback = "一次最多转发到 \(ForwardMessagesCommand.maximumTargetRooms) 个会话。"
        }
    }
}

private struct CopyAttachmentsSheet: View {
    @Bindable var store: ConversationDetailStore
    let message: ConversationMessageItem
    @Environment(\.dismiss) private var dismiss
    @State private var profilePageID = UUID()
    @State private var selectedTarget: String?
    @State private var feedback: String?

    var body: some View {
        NavigationStack {
            List {
                if store.forwardTargets.isEmpty {
                    ContentUnavailableView("没有可用的目标会话", systemImage: "bubble.left.and.bubble.right")
                }
                ForEach(store.forwardTargets) { target in
                    Button { selectedTarget = target.roomID } label: {
                        HStack {
                            ConversationLabelView(label: target.label)
                            Spacer()
                            if selectedTarget == target.roomID { ProgressView().accessibilityLabel("正在保存复制操作") }
                        }
                    }
                    .disabled(selectedTarget != nil)
                    .accessibilityHint("复制附件到此会话")
                    .accessibilityIdentifier("im.message.copy.target.\(target.roomID)")
                }
                if let feedback { Text(feedback).foregroundStyle(.secondary) }
            }
            .navigationTitle("复制附件到")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("返回") { dismiss() } } }
            .task(id: selectedTarget) {
                guard let target = selectedTarget else { return }
                let saved = await store.copyAttachments(message, to: target)
                guard !Task.isCancelled else { return }
                if saved { dismiss() }
                else { feedback = store.messageActionFeedback; selectedTarget = nil }
            }
        }
        .authorPresentationPage(context: .list(profilePageID))
    }
}

private struct MessageEditSheet: View {
    @Bindable var store: ConversationDetailStore
    let message: ConversationMessageItem
    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(store: ConversationDetailStore, message: ConversationMessageItem) {
        self.store = store
        self.message = message
        _text = State(initialValue: message.text)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextEditor(text: $text)
                    .frame(minHeight: 140)
                    .accessibilityLabel("消息内容")
                    .accessibilityIdentifier("im.message.edit-text")
                if let feedback = store.messageActionFeedback {
                    Text(feedback)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("im.message.edit-feedback")
                }
            }
            .navigationTitle("编辑消息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .accessibilityIdentifier("im.message.edit-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let editedText = text
                        Task {
                            if await store.editMessage(message, text: editedText) {
                                dismiss()
                            }
                        }
                    }
                    .disabled(
                        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || text == message.text
                            || !store.canEditMessage(message)
                    )
                    .accessibilityValue(store.isMessageActionInFlight(message) ? "正在保存消息操作" : "")
                    .accessibilityIdentifier("im.message.edit-save")
                }
            }
        }
    }
}
