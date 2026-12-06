import Foundation
import IMClientKit
import IMCore
import Observation
import UniformTypeIdentifiers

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
    private let profileDirectory: ProfileDirectoryActor?
    private let avatarStore: AvatarImageStore?
    @ObservationIgnored private var profileLoadTask: Task<Void, Never>?
    @ObservationIgnored private var profileSubscriptionID: UUID?
    private(set) var listRevision: UInt64 = 0
    private(set) var items: [ConversationListItem] = [] { didSet { listRevision &+= 1 } }
    private(set) var profileDisplays: [ProfileSubject: ProfileDisplay] = [:]
    private(set) var profileAvatars: [ProfileSubject: SendableImage] = [:]
    @ObservationIgnored private var profileAvatarKeys: [ProfileSubject: ResourceKey] = [:]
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
        profileDirectory = environment.identity?.directory
        avatarStore = environment.identity?.avatars
    }

    func profileAvatar(for item: ConversationListItem) -> SendableImage? {
        switch item.kind {
        case .group:
            guard let roomID = try? RoomID(item.id) else { return nil }
            return profileAvatars[.group(roomID)]
        case .direct, .unknown:
            guard let userID = item.presentationKey?.userID else { return nil }
            return profileAvatars[.user(userID, .directPeer)]
        }
    }

    func profileAvatar(for request: DirectRoomPending) -> SendableImage? {
        profileAvatars[.user(request.command.targetUserID, .contact)]
    }

    private func loadProfileAvatars(_ displays: [ProfileSubject: ProfileDisplay]) {
        guard let avatarStore else { return }
        for (subject, display) in displays {
            guard let key = display.avatar else {
                profileAvatars[subject] = nil
                profileAvatarKeys[subject] = nil
                continue
            }
            if profileAvatarKeys[subject] == key, profileAvatars[subject] != nil { continue }
            profileAvatarKeys[subject] = key
            let roomID: RoomID? = if case .group(let room) = subject { room } else { nil }
            let request = AvatarResourceRequest(key: key, roomID: roomID)
            Task { [weak self] in
                let image = await avatarStore.image(for: request, pixels: 160)
                guard !Task.isCancelled, let self, let image else { return }
                self.profileAvatars[subject] = image
            }
        }
    }

    func profileDisplay(for item: ConversationListItem) -> ProfileDisplay? {
        switch item.kind {
        case .group:
            guard let roomID = try? RoomID(item.id) else { return nil }
            return profileDisplays[.group(roomID)]
        case .direct, .unknown:
            guard let userID = item.presentationKey?.userID else { return nil }
            return profileDisplays[.user(userID, .directPeer)]
        }
    }

    func profileDisplay(for request: DirectRoomPending) -> ProfileDisplay? {
        profileDisplays[.user(request.command.targetUserID, .contact)]
    }

    private func profileSubjects() -> Set<ProfileSubject> {
        var subjects = Set<ProfileSubject>()
        for item in items {
            if item.kind.isGroup, let roomID = try? RoomID(item.id) {
                subjects.insert(.group(roomID))
            } else if let userID = item.presentationKey?.userID {
                subjects.insert(.user(userID, .directPeer))
            }
        }
        for request in directConversationRequests {
            subjects.insert(.user(request.command.targetUserID, .contact))
        }
        return subjects
    }

    private func startProfileObservation() {
        guard let profileDirectory else { return }
        let subjects = profileSubjects()
        profileLoadTask?.cancel()
        if let profileSubscriptionID {
            Task { await profileDirectory.unsubscribe(profileSubscriptionID) }
        }
        profileSubscriptionID = nil
        profileLoadTask = Task { [weak self] in
            guard let self else { return }
            let subscription = await profileDirectory.subscribe(to: subjects)
            self.profileSubscriptionID = subscription.id
            let initial = await profileDirectory.resolve(subjects)
            guard !Task.isCancelled else {
                await profileDirectory.unsubscribe(subscription.id)
                return
            }
            self.profileDisplays = initial
            self.loadProfileAvatars(initial)
            for await update in subscription.updates {
                guard !Task.isCancelled else { break }
                self.profileDisplays.merge(update.displays) { _, new in new }
                for subject in update.removed {
                    self.profileDisplays[subject] = nil
                    self.profileAvatars[subject] = nil
                    self.profileAvatarKeys[subject] = nil
                }
                self.loadProfileAvatars(update.displays)
            }
            await profileDirectory.unsubscribe(subscription.id)
        }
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
        let directory = GroupDirectoryStore(
            reader: dataSource as? any GroupDirectoryReading,
            notifier: projectionChangeNotifier,
            profileDirectory: profileDirectory,
            avatarStore: avatarStore
        )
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
            startProfileObservation()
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
        if items.contains(where: { $0.kind.directAccountKind != nil && $0.presentationKey?.userID == identity.userID }) {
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
