import Foundation
import IMClientKit
import IMCore

/// 界面功能到 SQLite 投影的边界。
///
/// 所有标识都在该边界完成解析，非法数据绝不会变成可导航的路由。
protocol ConversationTitleReading: Sendable {
    func currentTitle(in roomID: RoomID) async throws -> String?
}

protocol DiscoveredConversationRefreshing: Sendable {
    func refreshDiscoveredConversations(roomIDs: [RoomID]) async throws
}

protocol ConversationSendTimelineReading: Sendable {
    func sendTimeline(in roomID: RoomID, for userID: UserID, before cursor: ConversationTimelineCursor?,
                      limit: Int, pendingPage: Int) async throws -> (ConversationTimelinePage, PendingResourceSendSnapshot)
    func sendTimelineChanges(in roomID: RoomID, page: Int) async -> AsyncThrowingStream<Void, any Error>
}

actor GRDBConversationDataSource: ConversationSendTimelineReading, GroupDirectoryReading, DiscoveredConversationRefreshing, ConversationTitleReading, ConversationDataSource, ConversationSendingCapabilityReading, ConversationFavoritesReading, ConversationMessageSearching, ConversationMessageSearchProgressReading, GroupAnnouncementReading, GroupRolePolicyAccessing {
    private let groups: GroupService?
    private let searchBusiness: SearchService
    private var business: ConversationService?
    private let localStore: GRDBLocalSyncStore
    private let requiresLocalReadAuthorization: Bool
    private let requestLatestVisible: @Sendable ([RoomID]) async throws -> Void
    init(localStore: GRDBLocalSyncStore, requiresLocalReadAuthorization: Bool = false, business: ConversationService? = nil, search: SearchService? = nil, groups: GroupService? = nil, requestLatestVisible: @escaping @Sendable ([RoomID]) async throws -> Void) {
        self.groups = groups
        self.business = business
        self.searchBusiness = search ?? SearchService(store: localStore)
        self.localStore = localStore
        self.requiresLocalReadAuthorization = requiresLocalReadAuthorization
        self.requestLatestVisible = requestLatestVisible
    }

    private func service(for userID: String) throws -> ConversationService {
        let id = try UserID(userID)
        if let business {
            guard business.accountID == id else { throw ConversationServiceError.invalidQuery }
            return business
        }
        // Compatibility construction for offline/performance fixtures. Production receives
        // the account-owned facade from ClientSession.
        let created = ConversationService(accountID: id, store: localStore,
            requiresAuthorization: requiresLocalReadAuthorization, requestLatestVisible: requestLatestVisible)
        business = created
        return created
    }

    func refreshDiscoveredConversations(roomIDs: [RoomID]) async throws {
        for start in stride(from: 0, to: roomIDs.count, by: 100) {
            try Task.checkCancellation()
            try await requestLatestVisible(Array(roomIDs[start..<min(start + 100, roomIDs.count)]))
        }
    }

    func groupDirectoryPage(matching query: String, after cursor: ClientGroupDirectoryCursor?, limit: Int) async throws -> ClientGroupDirectoryPage {
        if let groups { return try await groups.page(matching: query, after: cursor, limit: limit) }
        return try await localStore.groupDirectoryPage(matching: query, after: cursor, limit: limit)
    }

    func currentTitle(in roomID: RoomID) async throws -> String? {
        try await localStore.conversationTitles(for: [roomID])[roomID]
    }

    /// 该房间是否已被服务端保留裁剪掉一段历史。
    ///
    /// 缺口是永久的：服务端已经删掉那段事件，任何客户端都补不回来。界面必须显式告知，
    /// 而不是把最近窗口当成完整历史展示。
    func roomLogHistoryIsIncomplete(roomID: String) async throws -> Bool {
        try await localStore.roomLogHistoryIsIncomplete(roomID: .init(roomID))
    }

    /// 读取进入房间推进已读线所需的本地事实。
    ///
    /// 房间头来自已验证的房间同步状态，本地已应用序号来自投影库。两者
    /// 都可能缺失：恢复任务尚未核对该房间，或本地还没有任何该房间的事件证据。
    ///
    /// - Parameter roomID: 目标房间标识。
    /// - Returns: 已知的房间头与本地已应用序号。
    /// - Throws: 本地读取失败。
    func roomReadCheckpoint(roomID: String) async throws -> ConversationRoomReadCheckpoint {
        let parsedRoomID = try RoomID(roomID)
        if let business {
            let value = try await business.readCheckpoint(in: parsedRoomID)
            return .init(knownHead: value.knownHead, appliedRoomSequence: value.appliedRoomSequence)
        }
        // Compatibility fixtures without an account facade retain their original facts.
        let applied = try await localStore.roomAppliedRoomSequence(roomID: parsedRoomID)
        // 状态未知时房间头未知：界面只按本地已应用序号推进，不会凭空跳到未知的 head。
        let states = try await localStore.roomUnreadSnapshot(roomIDs: [parsedRoomID])
        return .init(
            knownHead: states[parsedRoomID]?.head,
            appliedRoomSequence: applied > 0 ? applied : nil
        )
    }

    func allConversationSummaries(for userID: String, isArchived: Bool) async throws -> [ConversationListItem] {
        let pages = try await service(for: userID).allConversations(isArchived: isArchived)
        return pages.flatMap { Self.listPage($0.page, userID: userID, unread: $0.unread).items }
    }

    func conversationSummaryPage(for userID: String, isArchived: Bool,
        before cursor: ClientConversationListCursor?, limit: Int) async throws -> ConversationListPage {
        let value = try await service(for: userID).list(isArchived: isArchived, before: cursor, limit: limit)
        return Self.listPage(value.page, userID: userID, unread: value.unread)
    }

    private static func listPage(_ page: ClientConversationListPage, userID: String, unread: [RoomID: UInt64]) -> ConversationListPage {
        let items = page.entries.map { entry in
            let directTitle = entry.directIdentity.map { identity in
                ProfileResolver.resolve(
                    userID: identity.publicIdentity.userID,
                    profile: entry.directProfileView,
                    alias: nil,
                    groupMember: nil,
                    surface: .directConversation
                ).displayName
            }
            let kind: ConversationKind = if entry.roomProfile != nil {
                .group
            } else if let identity = entry.directIdentity {
                .direct(accountKind: identity.publicIdentity.accountKind)
            } else {
                .unknown
            }
            return ConversationListItem(
                id: entry.roomID.rawValue,
                title: entry.roomProfile?.title ?? directTitle ?? Self.roomTitle(entry.roomID.rawValue),
                preview: entry.latestVisible.map { snapshot in
                    snapshot.latest.map { Self.preview(for: $0.summary) } ?? "暂无消息"
                } ?? entry.lastMessage.map { Self.preview(for: $0.summary) } ?? "暂无消息",
                lastActivity: entry.lastActivity,
                isOutgoing: entry.latestVisible.map { $0.latest?.senderID.rawValue == userID } ?? (entry.lastMessage?.senderUserID.rawValue == userID),
                kind: kind,
                isPinned: entry.isPinned,
                isArchived: entry.isArchived,
                muteUntil: entry.muteUntil,
                unreadCount: unread[entry.roomID],
                presentationKey: entry.directIdentity.map { .init(userID: $0.publicIdentity.userID, context: .directConversation) }
            )
        }
        return .init(items: items, nextCursor: page.nextCursor)
    }

    static func mergingEmptyProjectionItems(
        messageItems: [ConversationListItem],
        profiles: [ClientRoomProfileProjection],
        directIdentities: [ClientDirectRoomIdentity],
        directTitles: [RoomID: String]? = nil,
        conversationStates: [RoomID: ClientConversationState] = [:]
    ) -> [ConversationListItem] {
        let messageRoomIDs = Set(messageItems.map(\.id))
        let emptyProfileItems: [ConversationListItem] = profiles.compactMap { profile in
            guard !messageRoomIDs.contains(profile.roomID.rawValue) else { return nil }
            return ConversationListItem(
                id: profile.roomID.rawValue,
                title: profile.title,
                preview: "暂无消息",
                lastActivity: profile.createdAt,
                isOutgoing: false,
                kind: .group,
                isPinned: conversationStates[profile.roomID]?.isPinned ?? false,
                isArchived: conversationStates[profile.roomID]?.isArchived ?? false,
                muteUntil: conversationStates[profile.roomID]?.muteUntil
            )
        }
        let representedRoomIDs = messageRoomIDs.union(emptyProfileItems.map(\.id))
        let emptyDirectItems: [ConversationListItem] = directIdentities.compactMap { identity in
            // Direct-room profiles are durable sync projections. The local
            // lookup cache may temporarily be the only available title while
            // the creation sync is in flight, so it must still make the empty
            // direct room discoverable without exposing an opaque room ID.
            guard !representedRoomIDs.contains(identity.roomID.rawValue) else { return nil }
            return ConversationListItem(
                id: identity.roomID.rawValue,
                title: directTitles?[identity.roomID] ?? identity.publicIdentity.displayName,
                preview: "暂无消息",
                lastActivity: identity.roomCreatedAt,
                isOutgoing: false,
                kind: .direct(accountKind: identity.publicIdentity.accountKind),
                isPinned: conversationStates[identity.roomID]?.isPinned ?? false,
                isArchived: conversationStates[identity.roomID]?.isArchived ?? false,
                muteUntil: conversationStates[identity.roomID]?.muteUntil,
                presentationKey: .init(userID: identity.publicIdentity.userID, context: .directConversation)
            )
        }
        return (messageItems + emptyProfileItems + emptyDirectItems).sorted { lhs, rhs in
            if lhs.isArchived != rhs.isArchived { return !lhs.isArchived }
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            return lhs.lastActivity == rhs.lastActivity ? lhs.id < rhs.id : lhs.lastActivity > rhs.lastActivity
        }
    }

    func timelinePage(
        in roomID: String,
        for userID: String,
        before cursor: ConversationTimelineCursor?,
        limit: Int
    ) async throws -> ConversationTimelinePage {
        let value = try await service(for: userID).timeline(in: RoomID(roomID), before: cursor.map {
            .init(timelineSequence: $0.timelineSequence, itemID: $0.itemID, kind: $0.kind)
        }, limit: limit)
        return try await makeTimelinePage(value.page, roomID: RoomID(roomID), userID: userID)
    }

    func sendTimeline(in roomID: RoomID, for userID: UserID, before cursor: ConversationTimelineCursor?,
                      limit: Int, pendingPage: Int) async throws -> (ConversationTimelinePage, PendingResourceSendSnapshot) {
        let snapshot = try await service(for: userID.rawValue).timeline(in: roomID, before: cursor.map {
            .init(timelineSequence: $0.timelineSequence, itemID: $0.itemID, kind: $0.kind)
        }, limit: limit, pendingPage: pendingPage)
        return (try await makeTimelinePage(snapshot.page, roomID: roomID, userID: userID.rawValue), snapshot.pending)
    }

    func sendTimelineChanges(in roomID: RoomID, page: Int) -> AsyncThrowingStream<Void, any Error> {
        localStore.resourceSendChanges(in: roomID, page: page)
    }

    func timelineWindow(in roomID: String, for userID: String, around messageID: String, before: Int, after: Int) async throws -> ConversationTimelineLocation {
        let location = try await service(for: userID).locate(in: RoomID(roomID), messageID: MessageID(messageID), before: before, after: after)
        switch location {
        case .unavailable: return .unavailable
        case .withdrawn: return .withdrawn
        case .found(let window):
            return .found(page: try await makeTimelinePage(window.page, roomID: RoomID(roomID), userID: userID), newerBoundary: window.newerBoundary.map {
                .init(timelineSequence: $0.timelineSequence, itemID: $0.itemID, kind: $0.kind)
            })
        }
    }

    private func makeTimelinePage(_ page: ClientConversationTimelinePage, roomID: RoomID,
                                  userID: String) async throws -> ConversationTimelinePage {
        let renderedMessages: [ConversationTimelineItem] = page.messages.map { message in
            .message(
                Self.messageItem(
                    message,
                    userID: userID,
                    pinnedMessageIDs: page.pinnedMessageIDs,
                    directReceipt: page.directReadReceipt,
                    localSendIntentID: page.localSendIntentIDs[message.messageID]
                ),
                timelineSequence: message.timelineSequence
            )
        }
        let renderedActivities: [ConversationTimelineItem] = page.activities.map { activity in
            let kind: ConversationTimelineItem.Activity.Kind = switch activity.kind {
            case .directMessageRestricted: .directMessageRestricted
            case .systemAccountReadOnly: .systemAccountReadOnly
            }
            return .activity(.init(id: activity.id, timelineSequence: activity.timelineSequence, kind: kind, createdAt: activity.createdAt))
        }
        let items = (renderedMessages + renderedActivities).sorted { lhs, rhs in
            if lhs.timelineSequence != rhs.timelineSequence { return lhs.timelineSequence < rhs.timelineSequence }
            if lhs.storageItemID != rhs.storageItemID { return lhs.storageItemID < rhs.storageItemID }
            return lhs.cursor.kind.rawValue < rhs.cursor.kind.rawValue
        }
        let participants = await participantBasicInfo(for: page, roomID: roomID)
        return .init(
            items: items,
            olderCursor: page.olderCursor.map {
                .init(timelineSequence: $0.timelineSequence, itemID: $0.itemID, kind: $0.kind)
            },
            participants: participants
        )
    }

    private func participantBasicInfo(for page: ClientConversationTimelinePage,
                                      roomID: RoomID) async -> [ParticipantBasicInfo] {
        let senders = Set(page.messages.map(\.senderUserID))
        guard !senders.isEmpty else { return [] }
        let ids = Array(senders)
        let cached = (try? await localStore.participantBasicInfo(roomID: roomID, userIDs: ids)) ?? [:]
        let profiles = (try? await localStore.profileViews(userIDs: ids)) ?? [:]
        var result: [UserID: ParticipantBasicInfo] = [:]
        for userID in ids {
            if let value = cached[userID] { result[userID] = value; continue }
            guard let profile = profiles[userID], profile.state == .active,
                  let displayName = profile.publicIdentity?.displayName else { continue }
            result[userID] = .init(
                userID: userID,
                roomID: roomID,
                displayName: displayName,
                avatar: profile.avatar.map { .init(home: .account(userID), mediaID: $0.mediaID) },
                revision: profile.revision.rawValue
            )
        }
        return result.values.sorted { $0.userID.rawValue < $1.userID.rawValue }
    }

    func directSendingCapability(in roomID: String) async throws -> Bool? {
        try await localStore.directSendingCapability(roomID: .init(roomID))?.canSend
    }

    func groupAnnouncement(in roomID: String) async throws -> ClientGroupAnnouncement? {
        if let groups { return try await groups.announcement(in: .init(roomID)) }
        return try await localStore.groupAnnouncement(roomID: .init(roomID))
    }

    func groupRolePolicyState(in roomID: String) async throws -> ClientGroupRolePolicyState {
        if let groups { return try await groups.rolePolicy(in: .init(roomID)) }
        return try await localStore.groupRolePolicyState(roomID: .init(roomID))
    }

    func retryGroupRolePolicyRecovery(in roomID: String) async throws -> ClientGroupRolePolicyState {
        if let groups { return try await groups.retryRolePolicy(in: .init(roomID)) }
        _ = try await localStore.resumeRolePolicyBaseline(roomID: .init(roomID))
        return try await localStore.groupRolePolicyState(roomID: .init(roomID))
    }

    func searchMessages(_ request: MessageSearchRequest) async throws -> MessageSearchPage {
        try await searchBusiness.search(request)
    }

    func searchConversationContext(roomID: RoomID) async throws -> ClientConversationLookupContext? {
        try await searchBusiness.conversationContext(in: roomID)
    }

    func messageSearchIndexUpdates() async -> AsyncThrowingStream<MessageSearchIndexSnapshot, any Error> {
        await searchBusiness.updates()
    }

    func messageSearchIndexProgress() async throws -> MessageSearchIndexProgress {
        try await searchBusiness.progress()
    }

    func favorite(id: UUID) async throws -> LocalFavorite? {
        try await localStore.favorite(id: id)
    }

    func favoritePage(before: FavoriteCursor?) async throws -> LocalFavoritePage {
        try await localStore.favoritePage(before: before, limit: 50)
    }

    func favoriteChanges() async -> AsyncThrowingStream<Void, any Error> {
        await localStore.favoriteChanges()
    }

    private static func roomTitle(_ roomID: String) -> String {
        // A room ID is an opaque routing key, never product-facing identity.
        // Known group and direct titles are resolved above; this conservative
        // fallback is for an in-flight sync record whose profile has not yet
        // arrived.
        _ = roomID
        return "会话"
    }

    private static func preview(for summary: MessageSummary) -> String {
        switch summary {
        case .text(let text): text
        case .attachment: "[附件]"
        case .withdrawn: "消息已撤回"
        case .empty: ""
        }
    }

    private static func messageItem(
        _ message: ClientMessageProjection,
        userID: String,
        pinnedMessageIDs: Set<MessageID>,
        directReceipt: DirectReadReceiptProjection?,
        localSendIntentID: UUID? = nil
    ) -> ConversationMessageItem {
        .init(
            id: message.messageID.rawValue,
            roomSequence: message.roomSequence,
            revision: message.messageRevision,
            body: message.isWithdrawn ? .text("消息已撤回", entities: []) : message.body,
            media: message.isWithdrawn ? [] : message.media,
            mediaPresentations: message.isWithdrawn ? [] : message.mediaPresentations,
            mentions: message.isWithdrawn ? [] : message.mentions,
            replyTo: message.isWithdrawn ? nil : message.replyTo,
            createdAt: message.createdAt,
            isOutgoing: message.senderUserID.rawValue == userID,
            isWithdrawn: message.isWithdrawn,
            isReadByPeer: message.senderUserID.rawValue == userID
                && (directReceipt?.readThroughRoomSequence ?? 0) >= message.roomSequence,
            isPinnedInGroup: pinnedMessageIDs.contains(message.messageID),
            isForwarded: !message.isWithdrawn && message.forwardedFrom != nil,
            senderUserID: message.senderUserID, localSendIntentID: localSendIntentID
        )
    }

}
