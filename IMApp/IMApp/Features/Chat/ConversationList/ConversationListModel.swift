import Foundation
import IMClientKit
import IMCore
import Observation
import UniformTypeIdentifiers

protocol PersonalPreferenceManaging: Sendable {
    func preferenceUpdates(limit: Int) async -> AsyncThrowingStream<[PersonalPreferencePending], any Error>
    func desiredPreferenceTarget(_ fallback: PersonalPreferenceTarget) async throws -> PersonalPreferenceTarget
    func resumePreference(_ id: UUID) async throws
    func discardPreference(_ id: UUID) async throws
}

@MainActor
@Observable
final class ConversationListStore {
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
    private let conversationStateChanger: (any ConversationStateChanging)?
    private let directConversationOpener: (any DirectConversationOpening)?
    private let publicIdentityResolver: (any ConversationPublicIdentityResolving)?
    private let groupConversationCreator: (any GroupConversationCreating)?
    private let projectionChangeNotifier: ProjectionChangeNotifier?
    struct SnapshotFeedEvent: Sendable {
        let revision: UInt64
        let archived: Bool
        let collection: ConversationListCollection
        let pending: [DirectRoomPending]
    }

    private(set) var listRevision: UInt64 = 0
    private(set) var unmutedUnreadBadgeCount: Int = 0
    private(set) var collection: ConversationListCollection = .empty {
        didSet {
            listRevision &+= 1
            publishSnapshotFeed()
            prioritizeTopVisibleRoomsIfNeeded()
        }
    }

    /// Owned by the signed-in root, including when a detail page or the hidden list is open.
    /// A missing account snapshot must not clear a badge that APNs just delivered.
    func observeUnreadBadge(update: @MainActor @Sendable @escaping (Int) async -> Void) async {
        guard let reader = dataSource as? any AccountUnreadBadgeReading else { return }
        unreadBadgeUpdateHandler = update
        defer { unreadBadgeUpdateHandler = nil }
        func refreshBadge() async {
            guard !Task.isCancelled,
                  let count = try? await reader.accountUnreadBadgeCount(for: userID),
                  !Task.isCancelled else { return }
            let zeroed = locallyZeroedRoomIDs
            var snapshotUnmutedByRoom: [String: UInt64] = [:]
            if !zeroed.isEmpty, let incremental = dataSource as? any IncrementalConversationReading,
               let activeItems = try? await incremental.conversationSummaries(for: userID, roomIDs: zeroed, isArchived: false) {
                guard !Task.isCancelled else { return }
                let now = Date()
                for item in activeItems {
                    if let unread = item.unreadCount, unread > 0,
                       !item.isArchived, (item.muteUntil.map { $0 <= now } ?? true) {
                        snapshotUnmutedByRoom[item.id] = unread
                    }
                }
            }
            for (roomID, entry) in rawUnreadByRoom where snapshotUnmutedByRoom[roomID] == nil && !zeroed.contains(roomID) {
                if entry.isUnmutedActive {
                    snapshotUnmutedByRoom[roomID] = entry.count
                }
            }
            authoritativeBadgeSnapshot = (count, snapshotUnmutedByRoom)
            let effective = effectiveUnreadBadgeCount(from: (count, snapshotUnmutedByRoom))
            unmutedUnreadBadgeCount = effective
            await update(effective)
        }
        guard let projectionChangeNotifier else {
            await refreshBadge()
            return
        }
        for await _ in await projectionChangeNotifier.updates(scopes: .conversations) {
            guard !Task.isCancelled else { return }
            await refreshBadge()
        }
    }

    /// 仅供测试与兼容调用方使用的数组快照；生产热路径应直接读取 `collection`。
    var items: [ConversationListItem] { Array(collection) }
    @ObservationIgnored private let indexActor = ConversationListIndexActor()
    @ObservationIgnored private var feedSubscribers: [UUID: AsyncStream<SnapshotFeedEvent>.Continuation] = [:]
    @ObservationIgnored private var entryPrefetchTask: (roomID: String, task: Task<Void, Never>)?
    @ObservationIgnored private var entryImageTask: (roomID: RoomID, task: Task<Void, Never>)?
    @ObservationIgnored private var lastPrioritizedRoomIDs: [RoomID] = []
    @ObservationIgnored private var prioritizeRoomsTask: Task<Void, Never>?
    @ObservationIgnored private var activeConversationTokens: [UUID: String] = [:]
    @ObservationIgnored private var pendingLocalClearRoomID: String?
    @ObservationIgnored private var isForegroundActive = true
    @ObservationIgnored private var rawUnreadByRoom: [String: (count: UInt64, isUnmutedActive: Bool)] = [:]
    @ObservationIgnored private var authoritativeBadgeSnapshot: (total: Int, unmutedByRoom: [String: UInt64])?
    @ObservationIgnored private var unreadBadgeUpdateHandler: (@MainActor @Sendable (Int) async -> Void)?

    private var locallyZeroedRoomIDs: Set<String> {
        guard isForegroundActive else { return [] }
        var rooms = Set(activeConversationTokens.values)
        if let pendingLocalClearRoomID {
            rooms.insert(pendingLocalClearRoomID)
        }
        return rooms
    }

    /// 用户点击会话时立即本地清零未读数，消除分栏/切页等待 SQLite 与回执同步的延迟与闪烁。
    func markConversationSelectedLocally(roomID: String) {
        pendingLocalClearRoomID = roomID
        applyLocalUnreadClearImmediately(for: roomID)
    }

    /// 详情页实际可见后接管该房间的本地未读清零态，直至离开或切到后台。
    func markActiveConversationVisible(roomID: String, token: UUID) {
        activeConversationTokens[token] = roomID
        if pendingLocalClearRoomID == roomID {
            pendingLocalClearRoomID = nil
        }
        applyLocalUnreadClearImmediately(for: roomID)
    }

    /// 详情页离开后释放活跃态，后续未读状态统一以本地持久化与服务端回执为准。
    func markActiveConversationDisappeared(token: UUID) {
        guard let roomID = activeConversationTokens.removeValue(forKey: token) else { return }
        if pendingLocalClearRoomID == roomID {
            pendingLocalClearRoomID = nil
        }
        recomputeLocalBadgeIfNeeded()
    }

    func setSceneActive(_ active: Bool) {
        guard isForegroundActive != active else { return }
        isForegroundActive = active
        if active {
            for roomID in locallyZeroedRoomIDs {
                applyLocalUnreadClearImmediately(for: roomID)
            }
        }
        recomputeLocalBadgeIfNeeded()
    }

    private func applyLocalUnreadClearImmediately(for roomID: String) {
        guard isForegroundActive else { return }
        if let existing = collection.item(for: roomID), let unread = existing.unreadCount, unread > 0 {
            let isUnmutedActive = !existing.isArchived && (existing.muteUntil.map { $0 <= .now } ?? true)
            let previous = rawUnreadByRoom[roomID]?.count ?? 0
            let effectiveUnread = max(previous, unread)
            rawUnreadByRoom[roomID] = (effectiveUnread, isUnmutedActive)
            if isUnmutedActive, var snapshot = authoritativeBadgeSnapshot, snapshot.unmutedByRoom[roomID] == nil {
                snapshot.unmutedByRoom[roomID] = effectiveUnread
                authoritativeBadgeSnapshot = snapshot
            }
            let cleared = existing.withClearedUnread()
            collection = collection.replacingItem(cleared)
            Task { [indexActor] in
                await indexActor.updateExistingItem(cleared)
            }
        }
        recomputeLocalBadgeIfNeeded()
    }

    private func recordAuthoritativeUnread(_ items: [ConversationListItem], replaceAll: Bool) {
        if replaceAll {
            rawUnreadByRoom.removeAll(keepingCapacity: true)
        }
        let now = Date()
        for item in items {
            if let unread = item.unreadCount, unread > 0 {
                let isUnmutedActive = !item.isArchived && (item.muteUntil.map { $0 <= now } ?? true)
                rawUnreadByRoom[item.id] = (unread, isUnmutedActive)
            } else {
                rawUnreadByRoom.removeValue(forKey: item.id)
                if pendingLocalClearRoomID == item.id && !activeConversationTokens.values.contains(item.id) {
                    pendingLocalClearRoomID = nil
                }
            }
        }
    }

    private func applyingLocalUnreadOverrides(_ items: [ConversationListItem]) -> [ConversationListItem] {
        let zeroed = locallyZeroedRoomIDs
        guard !zeroed.isEmpty else { return items }
        return items.map { item in
            zeroed.contains(item.id) ? item.withClearedUnread() : item
        }
    }

    private func effectiveUnreadBadgeCount(from snapshot: (total: Int, unmutedByRoom: [String: UInt64])) -> Int {
        let zeroed = locallyZeroedRoomIDs
        guard !zeroed.isEmpty else { return snapshot.total }
        var deduction: UInt64 = 0
        for roomID in zeroed {
            if let snapshotCount = snapshot.unmutedByRoom[roomID] {
                deduction += snapshotCount
            }
        }
        return max(0, snapshot.total - Int(clamping: deduction))
    }

    private func recomputeLocalBadgeIfNeeded() {
        guard let snapshot = authoritativeBadgeSnapshot else { return }
        let effective = effectiveUnreadBadgeCount(from: snapshot)
        guard effective != unmutedUnreadBadgeCount else { return }
        unmutedUnreadBadgeCount = effective
        if let update = unreadBadgeUpdateHandler {
            Task { @MainActor in
                await update(effective)
            }
        }
    }

    /// 点击会话时并行预读本机图片和第一页未读事件。定位搜索结果时跳过无关的尾页。
    ///
    /// 底层 `GroupEventSyncEngine` 按房间串行化 `pageFlights[roomID]`，因此即使详情页
    /// 随后立即启动同步也不会产生重复网络请求。
    func prefetchRoomOnEntry(roomID: String, focusedMessageID: MessageID? = nil) {
        if focusedMessageID == nil, let room = try? RoomID(roomID) {
            prefetchEntryImages(in: room)
        } else {
            entryImageTask?.task.cancel()
            entryImageTask = nil
        }
        guard let synchronizer = environment.runtime.activeHybridGroupSynchronizer else { return }
        if entryPrefetchTask?.roomID == roomID { return }
        entryPrefetchTask?.task.cancel()
        let notifier = projectionChangeNotifier
        let dataSource = self.dataSource
        let task = Task { [weak self] in
            defer { if !Task.isCancelled { self?.entryPrefetchTask = nil } }
            guard !Task.isCancelled else { return }
            do {
                if let tailSync = synchronizer as? any ActiveHybridGroupTailSynchronizing,
                   let checkpoint = try? await dataSource.roomReadCheckpoint(roomID: roomID) {
                    let applied = checkpoint.appliedRoomSequence ?? 0
                    let isLarge = checkpoint.capacityClass == .large
                    let shouldUseTailFirst: Bool
                    if let knownHead = checkpoint.knownHead, knownHead > applied {
                        shouldUseTailFirst = isLarge || (knownHead - applied > ConversationDetailStore.tailFirstLagThreshold)
                    } else {
                        shouldUseTailFirst = isLarge && applied == 0
                    }
                    if shouldUseTailFirst {
                        if let result = try await tailSync.synchronizeTailPage(
                            roomID: roomID,
                            beforeRoomSequence: 0,
                            pageSize: ConversationDetailStore.initialTimelinePageSize
                        ), result.appliedEventCount > 0 {
                            await notifier?.publish(
                                .init(
                                    scopes: [.conversationTimeline, .conversations],
                                    requiresImmediateRefresh: true,
                                    roomIDs: [roomID]
                                )
                            )
                        }
                        return
                    }
                }
                if case .synchronized(let applied, _) = try await synchronizer.synchronizeOnePage(roomID: roomID),
                   applied > 0 {
                    await notifier?.publish(
                        .init(
                            scopes: [.conversationTimeline, .conversations],
                            requiresImmediateRefresh: true,
                            roomIDs: [roomID]
                        )
                    )
                }
            } catch {
                // 预拉取失败静默忽略，详情页打开后会按正常路径恢复。
            }
        }
        entryPrefetchTask = (roomID, task)
    }

    /// 只填充当前账号的缩略图缓存。详情页会从自己的最新快照确认消息仍可见。
    private func prefetchEntryImages(in room: RoomID) {
        guard entryImageTask?.roomID != room, let downloader = environment.media.downloader,
              let thumbnails = environment.media.thumbnails else { return }
        entryImageTask?.task.cancel()
        let source = dataSource, userID = self.userID
        let task = Task(priority: .userInitiated) { [weak self] in
            defer { if !Task.isCancelled { self?.entryImageTask = nil } }
            let limit = 8
            guard !Task.isCancelled,
                  let page = try? await source.timelinePage(in: room.rawValue, for: userID, before: nil, limit: limit)
            else { return }
            await withTaskGroup(of: Void.self) { group in
                var selected = Set<MediaID>()
                for item in page.items.suffix(limit).reversed() {
                    guard !Task.isCancelled, selected.count < 4 else { return }
                    guard case .message(let message, _) = item, !message.isWithdrawn,
                          let id = try? MessageID(message.id) else { continue }
                    let location = MediaMessageLocation(roomID: room, messageID: id)
                    for presentation in message.mediaPresentations {
                        guard !Task.isCancelled, selected.count < 4 else { return }
                        guard [.image, .animatedImage, .video].contains(presentation.kind),
                              selected.insert(presentation.mediaID).inserted else { continue }
                        group.addTask {
                            guard !Task.isCancelled else { return }
                            _ = try? await downloader.localBubblePreview(.init(mediaID: presentation.mediaID),
                                message: location, presentation: presentation, thumbnails: thumbnails)
                        }
                    }
                }
            }
        }
        entryImageTask = (room, task)
    }

    func cancelEntryImages(in room: RoomID) {
        guard entryImageTask?.roomID == room else { return }
        entryImageTask?.task.cancel()
        entryImageTask = nil
    }

    deinit {
        entryImageTask?.task.cancel()
        entryPrefetchTask?.task.cancel()
    }

    private func prioritizeTopVisibleRoomsIfNeeded() {
        guard let prioritize = environment.runtime.prioritizeVisibleRooms, !isShowingArchived else { return }
        var targets: [RoomID] = []
        targets.reserveCapacity(20)
        for item in collection.prefix(20) {
            if let roomID = try? RoomID(item.id) {
                targets.append(roomID)
            }
        }
        guard !targets.isEmpty, targets != lastPrioritizedRoomIDs else { return }
        lastPrioritizedRoomIDs = targets
        prioritizeRoomsTask?.cancel()
        prioritizeRoomsTask = Task {
            guard !Task.isCancelled else { return }
            await prioritize(targets)
        }
    }

    /// 订阅会话列表变更流（`bufferingNewest(1)`），订阅后立即产出当前状态，供视图层直连消费。
    func snapshotFeed() -> AsyncStream<SnapshotFeedEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<SnapshotFeedEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
        feedSubscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.feedSubscribers.removeValue(forKey: id)
            }
        }
        continuation.yield(currentFeedEvent())
        return stream
    }

    private func currentFeedEvent() -> SnapshotFeedEvent {
        SnapshotFeedEvent(
            revision: listRevision,
            archived: isShowingArchived,
            collection: collection,
            pending: directConversationRequests
        )
    }

    private func publishSnapshotFeed() {
        guard !feedSubscribers.isEmpty else { return }
        let event = currentFeedEvent()
        for continuation in feedSubscribers.values {
            continuation.yield(event)
        }
    }

    /// 按房间 ID 以 `O(1)` 读取会话实体。
    func item(for roomID: String) -> ConversationListItem? {
        collection.item(for: roomID)
    }

    /// 在后台索引 Actor 上以 `O(log n)` 查询精确排名。
    func rank(of roomID: String) async -> Int? {
        await indexActor.rank(of: roomID)
    }

    /// 按 0-based 排名以 `O(1)` 读取会话实体。
    func item(at index: Int) -> ConversationListItem? {
        guard index >= 0, index < collection.count else { return nil }
        return collection[index]
    }
    private(set) var favoriteMessages: [LocalFavorite] = []
    private var favoriteReadRequest: UUID?
    private(set) var isLoadingFavorites = false
    private(set) var favoritesFeedback: String?
    private(set) var favoritesNextCursor: FavoriteCursor?
    /// 当前是否展示归档列表。
    ///
    /// 收件箱与归档是同一份持久化投影上的两个不同视图；
    /// 归档不能仅仅把条目降级到收件箱底部。
    private(set) var isShowingArchived = false {
        didSet { publishSnapshotFeed() }
    }
    var visibleItems: [ConversationListItem] {
        collection.filter { $0.isArchived == isShowingArchived }
    }
    private(set) var state: State = .loading
    private(set) var directConversationFeedback: String?
    private(set) var directConversationRequests: [DirectRoomPending] = [] {
        didSet {
            listRevision &+= 1
            publishSnapshotFeed()
        }
    }
    private var discoveredDirectRoomIDs = Set<RoomID>()

    var pendingDirectConversationRequests: [DirectRoomPending] {
        guard !isShowingArchived else { return [] }
        return Self.pendingDirectRequests(directConversationRequests, conversations: collection)
    }

    nonisolated static func pendingDirectRequests<C: Sequence>(_ requests: [DirectRoomPending], conversations: C) -> [DirectRoomPending] where C.Element == ConversationListItem {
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
        if resetWindow {
            collection = .empty
            await indexActor.removeAll(keepingCapacity: true)
        }
        if state != .loaded || resetWindow { state = .loading }
        do {
            await recoverDiscoveredDirectConversations()
            try Task.checkCancellation()
            let refreshed = try await dataSource.allConversationSummaries(for: userID, isArchived: archived)
            try Task.checkCancellation()
            guard generation == refreshGeneration, archived == isShowingArchived else { return }
            recordAuthoritativeUnread(refreshed, replaceAll: true)
            let displayed = applyingLocalUnreadOverrides(refreshed)
            let updated = await indexActor.replaceAll(displayed, expectedArchived: archived)
            try Task.checkCancellation()
            guard generation == refreshGeneration, archived == isShowingArchived else { return }
            collection = updated
            recomputeLocalBadgeIfNeeded()
            ProjectionVisibilityScope.conversationCommit?.didPublishSnapshot()
            state = .loaded
            await restoreDurableGroupCreationStatusIfNeeded()
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, generation == refreshGeneration else { return }
            state = collection.isEmpty ? .failed : .loaded
            if !collection.isEmpty { conversationRefreshFeedback = "无法刷新会话列表，保留上次读取的内容。" }
        }
    }

    /// 根据投影变更通知执行增量或全量刷新。
    ///
    /// 当列表已加载、通知携带精确的受影响 `roomIDs` 且数据源支持增量读取时，
    /// 仅从 SQLite 重查这些房间，并在后台 `ConversationListIndexActor` 完成索引更新。
    func refresh(request: ProjectionChangeNotifier.Request) async {
        guard state == .loaded,
              let roomIDs = request.roomIDs,
              !roomIDs.isEmpty,
              let incremental = dataSource as? any IncrementalConversationReading
        else {
            await refresh()
            return
        }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let archived = isShowingArchived
        conversationRefreshFeedback = nil
        do {
            await recoverDiscoveredDirectConversations()
            try Task.checkCancellation()
            let fetched = try await incremental.conversationSummaries(
                for: userID,
                roomIDs: roomIDs,
                isArchived: archived
            )
            try Task.checkCancellation()
            guard generation == refreshGeneration, archived == isShowingArchived else { return }
            let fetchedIDs = Set(fetched.map(\.id))
            for missingID in roomIDs where !fetchedIDs.contains(missingID) {
                rawUnreadByRoom.removeValue(forKey: missingID)
            }
            recordAuthoritativeUnread(fetched, replaceAll: false)
            let displayed = applyingLocalUnreadOverrides(fetched)
            let (_, updated) = await indexActor.applyDelta(
                requestedRoomIDs: roomIDs,
                fetched: displayed,
                expectedArchived: archived
            )
            try Task.checkCancellation()
            guard generation == refreshGeneration, archived == isShowingArchived else { return }
            if let updated {
                collection = updated
            }
            recomputeLocalBadgeIfNeeded()
            ProjectionVisibilityScope.conversationCommit?.didPublishSnapshot()
            await restoreDurableGroupCreationStatusIfNeeded()
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, generation == refreshGeneration else { return }
            conversationRefreshFeedback = "无法刷新会话列表，保留上次读取的内容。"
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
        let file = try await downloader.downloadFavorite(.init(mediaID: attachment.mediaID), favoriteID: favoriteID)
        let borrowed = try await file.borrowFile()
        let exported = try await LocalMediaShareSheet.prepareLease(borrowed,
            kind: MediaPresentation.kind(forContentType: attachment.contentType), contentType: attachment.contentType,
            displayName: try? .init(attachment.name))
        do {
            guard let current = try await favorite(id: favoriteID), current.state == .saved,
                  current.snapshot.attachments.contains(attachment) else { throw MediaFileAccessError.unavailable }
            try Task.checkCancellation()
            return exported
        } catch {
            await exported.release()
            throw error
        }
    }

    /// 读取收藏图片/动图附件的缩略图（优先命中缓存，自动降采样解码并释放文件租约）。
    func favoriteImageThumbnail(
        _ attachment: FavoriteAttachment,
        in favoriteID: UUID,
        maximumPixelSize: Int = 240
    ) async -> PlatformImage? {
        let kind = MediaPresentation.kind(forContentType: attachment.contentType)
        guard kind == .image || kind == .animatedImage,
              let downloader = environment.media.downloader,
              let thumbnails = environment.media.thumbnails else { return nil }
        do {
            let file = try await downloader.downloadFavorite(.init(mediaID: attachment.mediaID), favoriteID: favoriteID)
            try Task.checkCancellation()
            let lease = try await file.borrowFile()
            defer { Task { await lease.release() } }
            guard !Task.isCancelled else { return nil }
            return await thumbnails.thumbnail(fileURL: lease.fileURL, maximumPixelSize: maximumPixelSize)?.image
        } catch {
            return nil
        }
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
        let item = collection.item(for: roomID)
        let title = explicitRoomTitles[roomID] ?? item?.title ?? "会话"
        let kind = explicitRoomKinds[roomID] ?? item?.kind ?? .unknown
        return .init(
            environment: environment,
            context: .init(
                roomID: roomID,
                title: title,
                kind: kind,
                makeForwardTargets: { [weak self] in
                    guard let self else { return [] }
                    return self.collection.compactMap { item in
                        guard item.id != roomID else { return nil }
                        return ConversationForwardTarget(roomID: item.id, label: .init(item: item))
                    }
                },
                initialDraft: initialDraft,
                initialMentionHandles: initialMentionHandles,
                presentationKey: explicitDirectPresentationKeys[roomID] ?? item?.presentationKey
            )
        )
    }

    func messageSearchStore(
        scope: MessageSearchScope = .allMessages,
        pageLimit: Int = 50
    ) -> ConversationSearchStore? {
        guard let messageSearcher else { return nil }
        return .init(
            searcher: messageSearcher,
            scope: scope,
            actorUserID: try? .init(userID),
            pageLimit: pageLimit
        )
    }

    var hasMessageSearcher: Bool { messageSearcher != nil }

    func matchingConversations(
        query rawQuery: String,
        localDisplay: LocalProfileDisplaySnapshot?
    ) -> (pending: [ConversationListSnapshot.Row], conversations: [ConversationListItem]) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return ([], []) }

        let pending: [ConversationListSnapshot.Row]
        if !isShowingArchived && !directConversationRequests.isEmpty {
            pending = Self.pendingDirectRequests(directConversationRequests, conversations: collection)
                .map { .pending($0, status: Self.directConversationRequestStatus($0)) }
                .filter { row in
                    guard case let .pending(request, status) = row else { return false }
                    return (request.publicIdentity?.displayName.localizedStandardContains(query) == true)
                        || status.localizedStandardContains(query)
                }
        } else {
            pending = []
        }

        let includePreviewFallback = messageSearcher == nil
        let matched = collection.filter { item in
            guard item.isArchived == isShowingArchived else { return false }
            if includePreviewFallback && item.preview.localizedStandardContains(query) {
                return true
            }
            switch ConversationLabel(item: item) {
            case .group(let title):
                return title.localizedStandardContains(query)
            case .profile(let key):
                guard let resolved = localDisplay?.value(for: key) else { return false }
                return resolved.name.localizedStandardContains(query)
                    || resolved.identity.displayName.localizedStandardContains(query)
            case .unavailable:
                return false
            }
        }
        return (pending, matched)
    }

    func observeProjectionChanges() async {
        guard let projectionChangeNotifier else {
            await refresh()
            return
        }
        await ProjectionRefreshObserver.run(await projectionChangeNotifier.updates(scopes: .conversations)) { [self] request in
            await refresh(request: request)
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
        let opened = Set(directConversationRequests.compactMap { request -> RoomID? in
            guard case .opened(let room, _)? = request.receipt?.outcome else { return nil }
            return room
        })
        let missing = opened.filter { collection.item(for: $0.rawValue) == nil }.subtracting(discoveredDirectRoomIDs)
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

    private func roomDestination(_ roomID: String) -> ConversationDestination? {
        guard let id = try? RoomID(roomID) else { return nil }
        return .room(.init(roomID: id))
    }

    private var localDirectIdentities: [UUID: PublicIdentity] = [:]

    func localDirectIdentity(for operationID: UUID) -> PublicIdentity? {
        localDirectIdentities[operationID] ?? directConversationRequests.first { $0.work.id == operationID }?.publicIdentity
    }

    /// Opening a known contact depends only on a local durable enqueue.
    /// Server room discovery and message delivery continue in the account runtime.
    func openLocalFirstDirectConversation(with identity: PublicIdentity) async -> ConversationDestination? {
        guard !isOpeningDirectConversation, identity.userID.rawValue != userID else { return nil }
        if collection.rooms.values.contains(where: { $0.kind.directAccountKind != nil && $0.presentationKey?.userID == identity.userID }) {
            if let roomID = await openDirectConversation(with: identity) { return roomDestination(roomID) }
            return nil
        }
        guard let recovering = directConversationOpener as? any DirectConversationRecovering else {
            if let roomID = await openDirectConversation(with: identity) { return roomDestination(roomID) }
            return nil
        }
        isOpeningDirectConversation = true
        defer { isOpeningDirectConversation = false }
        do {
            if let room = try await recovering.service.existingLocalRoom(with: identity.userID) {
                try Task.checkCancellation()
                registerLocalDirectRoom(room.rawValue, identity: identity)
                directConversationFeedback = nil
                return .init(roomID: room)
            }
            let id = try await recovering.service.enqueue(publicIdentity: identity)
            try Task.checkCancellation()
            localDirectIdentities[id] = identity
            directConversationFeedback = nil
            return .localDirect(.init(operationID: DirectRoomOperationID(uuid: id)))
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
            if let existing = collection.rooms.values.first(where: {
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

#if DEBUG
extension ConversationListStore {
    /// 供本地压测模拟器在后台 Actor 注入内存会话，不写入 SQLite，主线程仅做 `O(1)` 替换。
    func applySimulatedSeed(_ items: [ConversationListItem]) async -> Double {
        let archived = isShowingArchived
        let clock = ContinuousClock()
        let start = clock.now
        let updated = await indexActor.replaceAll(items, expectedArchived: archived)
        let duration = clock.now - start
        collection = updated
        state = .loaded
        return Double(duration.components.seconds) * 1_000_000
            + Double(duration.components.attoseconds) / 1e12
    }

    /// 供本地压测模拟器在后台 Actor 应用增量变更，返回 Delta 与后台索引耗时（微秒）。
    @discardableResult
    func applySimulatedDelta(
        requestedRoomIDs: Set<String>,
        fetched: [ConversationListItem]
    ) async -> (delta: ConversationListIndex.Delta, microseconds: Double) {
        let archived = isShowingArchived
        let clock = ContinuousClock()
        let start = clock.now
        let (delta, updated) = await indexActor.applyDelta(
            requestedRoomIDs: requestedRoomIDs,
            fetched: fetched,
            expectedArchived: archived
        )
        let duration = clock.now - start
        if let updated {
            collection = updated
        }
        let us = Double(duration.components.seconds) * 1_000_000
            + Double(duration.components.attoseconds) / 1e12
        return (delta, us)
    }

    /// 清除内存模拟数据并从 SQLite 重新加载真实会话列表。
    func restoreRealConversationsAfterSimulation() async {
        await refresh(resetWindow: true)
    }
}
#endif
