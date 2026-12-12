import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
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

    func withClearedUnread() -> ConversationListItem {
        guard let unreadCount, unreadCount > 0 else { return self }
        return ConversationListItem(
            id: id,
            title: title,
            preview: preview,
            lastActivity: lastActivity,
            isOutgoing: isOutgoing,
            kind: kind,
            isPinned: isPinned,
            isArchived: isArchived,
            muteUntil: muteUntil,
            unreadCount: 0,
            presentationKey: presentationKey
        )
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

/// 只由实际展示的时间线产生，异步回执必须再次匹配房间与窗口版本。
struct VisibleConversationMessage: Equatable, Sendable {
    let roomID: String
    let timelineRevision: UInt64
    let messageID: String
}

/// 同一份本地投影中已应用的进度和最新消息，供判断尾部是否只有元数据。
struct ConversationRoomReadCheckpoint: Equatable, Sendable {
    /// 服务端摘要给出的房间头；目录还没覆盖到该房间时为空。
    let knownHead: UInt64?
    /// 本设备已应用到本地的房间序号（含非消息事件）；没有本地证据时为空。
    let appliedRoomSequence: UInt64?
    let latestMessageSequence: UInt64?
    /// 群容量等级（`.large` 大群在进房时优先走 1-RTT 倒序尾部拉取）。
    let capacityClass: GroupCapacityClass?

    init(knownHead: UInt64?, appliedRoomSequence: UInt64?, latestMessageSequence: UInt64? = nil, capacityClass: GroupCapacityClass? = nil) {
        self.knownHead = knownHead
        self.appliedRoomSequence = appliedRoomSequence
        self.latestMessageSequence = latestMessageSequence
        self.capacityClass = capacityClass
    }

    /// 两件事都不知道：界面不推进已读线。
    static let unknown = Self(knownHead: nil, appliedRoomSequence: nil, capacityClass: nil)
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

enum FavoriteReadError: Error { case unavailable }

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

/// 可选扩展：支持 1-RTT 倒序尾部拉取与本地空洞区间按需补齐（Phase 4 Tail-First）。
protocol ActiveHybridGroupTailSynchronizing: ActiveHybridGroupSynchronizing {
    func synchronizeTailPage(
        roomID: String,
        beforeRoomSequence: UInt64,
        pageSize: Int
    ) async throws -> GroupEventTailApplyResult?
    func roomEventGaps(roomID: String) async throws -> [RoomEventGap]
}

extension ActiveHybridGroupSynchronizing {
    var usesRuntimeRecoveryClock: Bool { false }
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
