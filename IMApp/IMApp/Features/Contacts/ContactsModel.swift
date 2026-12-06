import Foundation
import IMClientKit
import IMCore
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class ContactsStore {
    let friendsViewport = ListViewport()
    let requestsViewport = ListViewport()

    enum State: Equatable {
        case loading
        case loaded
        case failed
    }

    enum AddFriendState: Equatable {
        case entering
        case resolving
        case resolved(PublicIdentityLookupSnapshot)
        case failed
    }

    private let dataSource: any ContactsReading
    private let identityResolver: any PublicIdentityPresentationResolving
    private(set) var socialPending:[SocialOperationPending]=[]
    private(set) var socialProposals:[SocialOperationProposal]=[]
    var socialConfirmation:SocialConfirmationProposal?
    private let socialOperations: any SocialOperationManaging
    private let directConversationOpener: any DirectConversationOpening
    private let currentUserID: UserID
    private let projectionChangeNotifier: ProjectionChangeNotifier?
    private var allItems: [String: ContactListItem] = [:]
    private var addFriendDemand = UUID()
    private var addFriendFlight: (id: UUID, task: Task<PublicIdentityLookupSnapshot, Error>)?
    private var refreshingGeneration = 0
    private var updatingUserIDs = Set<UserID>()
    private(set) var state: State = .loading
    private(set) var isStale = false
    private(set) var readFeedback: String?
    var canUseContactActions: Bool { state == .loaded && !isStale }
    private(set) var friends: [ContactListItem] = []
    private(set) var incomingRequests: [ContactListItem] = []
    private(set) var outgoingRequests: [ContactListItem] = []
    var incomingRequestCount: Int { incomingRequests.count }
    private(set) var feedback: String?
    private(set) var addFriendState: AddFriendState = .entering
    var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            friendsViewport.reset()
            friendsViewport.reconcile(ids: filteredFriends.map(\.id))
        }
    }
    var addFriendHandle = "" {
        didSet {
            guard oldValue != addFriendHandle else { return }
            invalidateAddFriendResolution()
        }
    }
    var resolvedAddFriend: PublicIdentityLookupSnapshot? {
        guard case .resolved(let snapshot) = addFriendState, snapshot.isValid() else { return nil }
        return snapshot
    }
    var addFriendExpiration: ContinuousClock.Instant? {
        guard case .resolved(let snapshot) = addFriendState else { return nil }
        return snapshot.deadline
    }

    init(
        dataSource: any ContactsReading,
        identityResolver: any PublicIdentityPresentationResolving,
        socialOperations: any SocialOperationManaging,
        directConversationOpener: any DirectConversationOpening,
        currentUserID: UserID,
        projectionChangeNotifier: ProjectionChangeNotifier? = nil,
        nameOperations: NameOperationService? = nil,
        profileNames: ProfileNameService? = nil
    ) {
        self.dataSource = dataSource
        self.identityResolver = identityResolver
        self.socialOperations = socialOperations
        self.directConversationOpener = directConversationOpener
        self.currentUserID = currentUserID
        self.projectionChangeNotifier = projectionChangeNotifier
        self.nameOperations = profileNames ?? nameOperations.map { ProfileNameService(service: $0) }
    }

    private let nameOperations: ProfileNameService?
    func nameEditor(for item: ContactListItem) -> NameEditorStore? {
        guard canUseContactActions, item.relationship == .friend, let nameOperations else { return nil }
        return .init(target: .contact(item.userID), service: nameOperations)
    }

    var filteredFriends: [ContactListItem] { friends(matching: searchQuery) }

    func friends(matching query: String) -> [ContactListItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping.lowercased()
        guard !needle.isEmpty else { return friends }
        return friends.filter { item in
            guard let identity = item.publicIdentity else { return false }
            return identity.displayName.precomposedStringWithCompatibilityMapping.lowercased().contains(needle)
                || identity.handle.description.precomposedStringWithCompatibilityMapping.lowercased().contains(needle)
        }
    }

    func profileActions(for target: UserID) -> UserProfileActionStore? {
        guard target != currentUserID else { return nil }
        return .init(target: target, manager: socialOperations, notifier: projectionChangeNotifier)
    }

    func item(userID: String) -> ContactListItem? {
        allItems[userID]
    }

    func isUpdating(_ item: ContactListItem) -> Bool {
        updatingUserIDs.contains(item.userID)
    }

    func loadInitialLocalContent() async {
        await loadDirectory(hydrate: false, revalidateProfiles: false)
    }

    func refresh(revalidateProfiles: Bool = false) async {
        await loadDirectory(hydrate: true, revalidateProfiles: revalidateProfiles)
    }

    private func loadDirectory(hydrate: Bool, revalidateProfiles: Bool) async {
        refreshingGeneration &+= 1
        let generation = refreshingGeneration
        if state == .failed { state = .loading }
        do {
            let directory = try await dataSource.directory()
            guard !Task.isCancelled, generation == refreshingGeneration else { return }
            publish(directory)
            guard hydrate else { return }
            let targets = directory.compactMap { revalidateProfiles || $0.publicIdentity == nil ? $0.userID : nil }
            guard !targets.isEmpty else { return }
            do {
                try await dataSource.hydrateRelationshipProfiles(for: targets)
            } catch {
                guard !Task.isCancelled, generation == refreshingGeneration else { return }
                if isAuthoritativeReadDenial(error) { throw error }
                feedback = "部分联系人资料暂不可更新。"
            }
            guard !Task.isCancelled, generation == refreshingGeneration else { return }
            let updated = try await dataSource.directory()
            guard !Task.isCancelled, generation == refreshingGeneration else { return }
            publish(updated)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == refreshingGeneration else { return }
            handleReadFailure(error)
        }
    }

    private func publish(_ directory: [ContactProjection]) {
        let items = makeItems(directory)
        let indexed = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        if indexed != allItems {
            allItems = indexed
            let updatedFriends = items.filter { $0.relationship == .friend }
            if friends != updatedFriends {
                let previousIDs = filteredFriends.map(\.id)
                friends = updatedFriends
                reconcile(friendsViewport, previous: previousIDs, current: filteredFriends.map(\.id))
            }
            let incoming = items.filter { $0.relationship == .incomingRequest }
            let outgoing = items.filter { $0.relationship == .outgoingRequest }
            if incoming != incomingRequests || outgoing != outgoingRequests {
                let previousIDs = (incomingRequests + outgoingRequests).map(\.id)
                incomingRequests = incoming
                outgoingRequests = outgoing
                reconcile(requestsViewport, previous: previousIDs, current: (incoming + outgoing).map(\.id))
            }
        }
        isStale = false
        readFeedback = nil
        state = .loaded
    }

    private func reconcile(_ viewport: ListViewport, previous: [String], current: [String]) {
        guard previous != current else { return }
        viewport.reconcile(ids: current)
        viewport.restore(to: viewport.anchorID)
    }

    private func isAuthoritativeReadDenial(_ error: Error) -> Bool {
        (error as? HTTPFailure)?.statusCode == 403
            || (error as? AuthSessionError) == .unauthenticated
            || (error as? AuthSessionError) == .sessionInvalidated
    }

    private func handleReadFailure(_ error: Error) {
        // Withdraw the observed confirmation, retaining its durable proposal.
        // A stale directory must not leave a new sensitive command enabled.
        socialConfirmation = nil
        let denied = isAuthoritativeReadDenial(error)
        if denied {
            publish([])
            friendsViewport.reset()
            requestsViewport.reset()
            refreshingGeneration &+= 1
            isStale = false
            readFeedback = "联系人访问权限已失效，请重新登录或重试。"
            state = .failed
        } else {
            isStale = true
            readFeedback = "刷新失败，显示上次联系人内容；刷新成功后可继续操作。"
            state = allItems.isEmpty ? .failed : .loaded
        }
    }

    func observeProjectionChanges() async {
        guard let projectionChangeNotifier else {
            await refresh()
            return
        }
        await ProjectionRefreshObserver.run(await projectionChangeNotifier.updates(scopes: .contacts)) { [self] in
            await refresh()
        }
    }

    func resolveAddFriend() async {
        let handle = addFriendHandle.trimmingCharacters(in: .whitespacesAndNewlines)
        let demand = UUID()
        addFriendDemand = demand
        if let previous = addFriendFlight {
            previous.task.cancel()
            // A noncooperative lookup still owns its slot until it returns.
            _ = await previous.task.result
        }
        guard addFriendDemand == demand else { return }
        guard !Task.isCancelled else {
            addFriendState = .entering
            return
        }
        guard let canonical = try? PublicHandle(handle) else {
            addFriendState = .failed
            feedback = "请输入有效的公开 ID。"
            return
        }
        addFriendState = .resolving
        feedback = nil
        let resolver = identityResolver
        let task = Task { try await resolver.resolveForPresentation(handle: canonical.rawValue) }
        addFriendFlight = (demand, task)
        defer { if addFriendFlight?.id == demand { addFriendFlight = nil } }
        do {
            let snapshot = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard addFriendDemand == demand else { return }
            guard snapshot.isValid(), snapshot.resolution.actorUserID == currentUserID,
                  snapshot.identity.handle == canonical else { throw PublicIdentityDirectoryClientError.invalidResponse }
            guard snapshot.identity.userID != currentUserID else {
                addFriendState = .failed
                feedback = "不能添加自己为好友。"
                return
            }
            addFriendState = .resolved(snapshot)
        } catch is CancellationError {
            if addFriendDemand == demand { addFriendState = .entering }
        } catch {
            // Preserve the directory's privacy boundary: the UI never says
            // whether a handle is absent, blocked, or otherwise unavailable.
            guard addFriendDemand == demand else { return }
            addFriendState = .failed
            feedback = "无法找到此用户或当前无法添加。"
        }
    }

    func sendFriendRequest() async {
        guard let snapshot = resolvedAddFriend,
              (try? PublicHandle(addFriendHandle.trimmingCharacters(in: .whitespacesAndNewlines))) == snapshot.identity.handle else {
            invalidateAddFriendResolution()
            feedback = "请先确认要添加的用户。"
            return
        }
        await changeRelationship(target: snapshot.identity.userID, action: .request)
    }

    func accept(_ item: ContactListItem) async {
        await changeRelationship(target: item.userID, action: .accept)
    }

    func reject(_ item: ContactListItem) async {
        await changeRelationship(target: item.userID, action: .reject)
    }

    func remove(_ item: ContactListItem) async {
        await changeRelationship(target: item.userID, action: .remove)
    }

    func block(_ item: ContactListItem) async {
        guard canUseContactActions else {
            feedback = "请刷新联系人后再操作。"
            return
        }
        guard !updatingUserIDs.contains(item.userID) else { return }
        updatingUserIDs.insert(item.userID)
        defer { updatingUserIDs.remove(item.userID) }
        feedback = nil
        do {
            let confirmationGeneration = refreshingGeneration
            let id=try await socialOperations.saveSocialProposal(action:.userBlock(.block),target:item.userID)
            let baseline=try await socialOperations.socialBaseline(target:item.userID)
            try Task.checkCancellation()
            guard confirmationGeneration == refreshingGeneration, canUseContactActions else { return }
            socialConfirmation = .init(snapshot:baseline,action:.userBlock(.block),proposalID:id)
        } catch is CancellationError {
            return
        } catch {
            feedback = "无法保存联系人操作，请稍后重试。"
        }
    }

    func openConversation(with item: ContactListItem) async -> String? {
        guard canUseContactActions else {
            feedback = "请刷新联系人后再打开会话。"
            return nil
        }
        guard let identity = item.publicIdentity else {
            feedback = "联系人资料暂不可用，请刷新后重试。"
            return nil
        }
        do {
            let roomID = try await directConversationOpener.openConversation(with: identity)
            try Task.checkCancellation()
            return roomID
        } catch DirectConversationOpeningState.queued {
            feedback = "已保存私聊请求，完成后会显示在会话列表中。再次点击可继续核对原请求。"
            return nil
        } catch DirectConversationOpeningState.expired {
            feedback = "私聊请求已过期，可重新发起。"
            return nil
        } catch DirectConversationOpeningState.rejected {
            feedback = "当前无法与对方创建私聊。"
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            feedback = "无法打开会话，请稍后重试。"
            return nil
        }
    }

    func resetAddFriend() {
        addFriendHandle = ""
        invalidateAddFriendResolution()
    }

    func invalidateAddFriendResolution() {
        addFriendDemand = UUID()
        addFriendFlight?.task.cancel()
        addFriendState = .entering
        feedback = nil
    }

    func expireAddFriendResolution(at now: ContinuousClock.Instant = .now) {
        guard case .resolved(let snapshot) = addFriendState, !snapshot.isValid(at: now) else { return }
        invalidateAddFriendResolution()
        feedback = "查找结果已过期，请重新查找。"
    }

    func observeSocialProposals() async {
        do { for try await values in await socialOperations.socialProposals() { guard !Task.isCancelled else {return};socialProposals=values } } catch is CancellationError {} catch {feedback="保存的联系人提案暂不可读。"}
    }
    private func canConfirmSocialAction(_ action: SocialOperationAction) -> Bool {
        if case .relationship(.request) = action { return !isStale && state != .failed }
        return canUseContactActions
    }
    func prepareSocialProposal(_ proposal:SocialOperationProposal) async {
        guard canConfirmSocialAction(proposal.action) else {
            feedback="请刷新联系人后再确认，提案已保留。"; return
        }
        let confirmationGeneration = refreshingGeneration
        do {
            let baseline=try await socialOperations.socialBaseline(target:proposal.targetUserID)
            try Task.checkCancellation()
            guard confirmationGeneration == refreshingGeneration, canConfirmSocialAction(proposal.action) else { return }
            socialConfirmation = .init(snapshot:baseline,action:proposal.action,proposalID:proposal.id)
        } catch is CancellationError { }
        catch {feedback="提案已保留，读取权威基线后才能确认。"}
    }
    func discardSocialProposal(_ id:UUID) async {
        do {try await socialOperations.discardSocialProposal(id:id)} catch {feedback="无法取消提案。"}
    }
    func observeSocialOperations() async {
        do { for try await values in await socialOperations.socialUpdates() { guard !Task.isCancelled else { return };socialPending=values } }
        catch is CancellationError {} catch { feedback="联系人操作状态暂时无法读取。" }
    }
    func confirmSocialOperation() async {
        guard let proposal=socialConfirmation else { return }
        socialConfirmation=nil
        guard canConfirmSocialAction(proposal.action) else { feedback="请刷新联系人后再确认，提案已保留。"; return }
        guard proposal.expiresAt > .now else { feedback="确认基线已过期，请重新读取后确认。";return }
        do { if let id=proposal.proposalID {try await socialOperations.confirmSocialProposal(id:id,snapshot:proposal.snapshot)} else {try await socialOperations.enqueueSocial(action:proposal.action,snapshot:proposal.snapshot)};feedback="原联系人操作已保存，正在核对。" }
        catch { feedback="无法保存联系人操作，请重新读取后确认。" }
    }
    func resumeSocialOperation(_ id:UUID) async {
        do { try await socialOperations.resumeSocialConfirmation(workID:id) } catch { feedback="无法继续核对原联系人操作。" }
    }
    private func changeRelationship(target: UserID, action: RelationshipAction) async {
        guard action == .request || canUseContactActions else {
            feedback = "请刷新联系人后再操作。"
            return
        }
        guard !updatingUserIDs.contains(target) else { return }
        updatingUserIDs.insert(target)
        defer { updatingUserIDs.remove(target) }
        feedback = nil
        do {
            let confirmationGeneration = refreshingGeneration
            let baseline=try await socialOperations.socialBaseline(target:target)
            try Task.checkCancellation()
            guard confirmationGeneration == refreshingGeneration, canConfirmSocialAction(.relationship(action)) else { return }
            try await socialOperations.enqueueSocial(action: .relationship(action), snapshot: baseline)
            feedback = "正在处理…"
        } catch is CancellationError {
            return
        } catch {
            feedback = "无法保存联系人操作，请稍后重试。"
        }
    }

    private func makeItems(_ projections: [ContactProjection]) -> [ContactListItem] {
        projections.compactMap { projection -> ContactListItem? in
            let relationship: ContactListItem.Relationship
            switch projection.state {
            case .accepted:
                relationship = .friend
            case .pending:
                relationship = projection.requestedByUserID == currentUserID ? .outgoingRequest : .incomingRequest
            case .none:
                return nil
            }
            return .init(
                userID: projection.userID,
                publicIdentity: projection.publicIdentity,
                relationship: relationship,
                updatedAt: projection.updatedAt
            )
        }
    }
}
