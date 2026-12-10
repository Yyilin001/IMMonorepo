import Foundation
import SwiftUI
import UIKit
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
@testable import IMApp

@MainActor
struct ContactsStoreTests {
    @Test(arguments: [false, true])
    func refreshFailureRetainsTransientContentButRevokesDeniedContent(denied: Bool) async throws {
        let account = try UserID("00000000-0000-0000-0000-000000000801")
        let friend = try makeIdentity(userID: "00000000-0000-0000-0000-000000000802", handle: "alice", displayName: "Alice")
        let source = ContactsDataSourceFake(projections: [.init(userID: friend.userID, state: .accepted,
            requestedByUserID: account, updatedAt: .now, publicIdentity: friend)], hydratedProfiles: [:])
        let changer = SocialOperationManagerFake(accountID: account)
        let store = makeStore(dataSource: source, currentUserID: account, socialOperations: changer)
        await store.refresh()
        let item = try #require(store.friends.first)
        await source.setReadFailure(.init(kind: denied ? .httpStatus : .transport, service: "contacts", statusCode: denied ? 403 : nil))
        await store.refresh()
        #expect(store.state == (denied ? .failed : .loaded))
        #expect(store.friends.count == (denied ? 0 : 1))
        #expect(store.isStale == !denied)
        #expect(store.readFeedback != nil)
        #expect(!store.canUseContactActions)
        await store.remove(item)
        #expect(await changer.actions().isEmpty)
        #expect(await store.openConversation(with: item) == nil)
        await source.setReadFailure(nil)
        await store.refresh()
        #expect(store.state == .loaded)
        #expect(!store.isStale)
        #expect(store.readFeedback == nil)
        #expect(store.canUseContactActions)
        await store.remove(item)
        #expect(await changer.actions() == [.relationship(.remove)])
    }

    @Test func refreshGroupsRelationshipProjectionsAndHydratesMissingContactCards() async throws {
        let currentUserID = try UserID("00000000-0000-0000-0000-000000000801")
        let friend = try makeIdentity(userID: "00000000-0000-0000-0000-000000000802", handle: "alice", displayName: "Alice")
        let incoming = try makeIdentity(userID: "00000000-0000-0000-0000-000000000803", handle: "bob", displayName: "Bob")
        let outgoing = try makeIdentity(userID: "00000000-0000-0000-0000-000000000804", handle: "carol", displayName: "Carol")
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let source = ContactsDataSourceFake(
            projections: [
                .init(userID: friend.userID, state: .accepted, requestedByUserID: currentUserID, updatedAt: date, publicIdentity: friend),
                .init(userID: incoming.userID, state: .pending, requestedByUserID: incoming.userID, updatedAt: date.addingTimeInterval(2), publicIdentity: nil),
                .init(userID: outgoing.userID, state: .pending, requestedByUserID: currentUserID, updatedAt: date.addingTimeInterval(1), publicIdentity: outgoing)
            ],
            hydratedProfiles: [incoming.userID: incoming]
        )
        let store = makeStore(dataSource: source, currentUserID: currentUserID)

        await store.refresh()

        #expect(store.state == .loaded)
        #expect(store.friends.map(\.displayName) == ["Alice"])
        #expect(store.incomingRequests.map(\.displayName) == ["Bob"])
        #expect(store.outgoingRequests.map(\.displayName) == ["Carol"])
        #expect(store.incomingRequestCount == 1)
        #expect(await source.hydratedRequests() == [[incoming.userID]])
    }

    @Test func addFriendSubmitsDurableIntentWithoutOptimisticallyCreatingAFriend() async throws {
        let currentUserID = try UserID("00000000-0000-0000-0000-000000000811")
        let target = try makeIdentity(userID: "00000000-0000-0000-0000-000000000812", handle: "target", displayName: "目标用户")
        let source = ContactsDataSourceFake(projections: [], hydratedProfiles: [:])
        let resolver = PublicIdentityResolverFake(identity: target, actorUserID: currentUserID)
        let changer = SocialOperationManagerFake(accountID: currentUserID)
        let store = makeStore(
            dataSource: source,
            currentUserID: currentUserID,
            identityResolver: resolver,
            socialOperations: changer
        )
        store.addFriendHandle = "@target"

        await store.resolveAddFriend()
        await store.sendFriendRequest()

        #expect(await changer.actions() == [.relationship(.request)])
        #expect(store.friends.isEmpty)
        #expect(store.incomingRequests.isEmpty)
        #expect(store.outgoingRequests.isEmpty)
        #expect(store.feedback == "正在处理…")
    }

    @Test(arguments: [false, true])
    func chatOpenedFromProfilePreservesTheContactBackStack(local: Bool) {
        let navigation = RootNavigationStore()
        navigation.select(.contacts)
        navigation.push(ContactsRoute.requests)
        navigation.push(ContactsRoute.contact(UserID(uuid: UUID())))
        let original = navigation.path
        let target: ConversationDestination = local
            ? .localDirect(.init(operationID: DirectRoomOperationID(uuid: UUID())))
            : .room(.init(roomID: RoomID(uuid: UUID())))
        navigation.pushConversation(target)
        #expect(navigation.selectedTab == .contacts)
        #expect(navigation.path.count == original.count + 1)
        navigation.popLast()
        #expect(navigation.path == original)
        #expect(navigation.selectedTab == .contacts)
    }

    @Test func invalidChatDoesNotChangeTheProfileBackStack() {
        let navigation = RootNavigationStore()
        navigation.select(.contacts)
        navigation.push(ContactsRoute.contact(UserID(uuid: UUID())))
        let original = navigation.path
        navigation.showConversation(roomID: "")
        #expect(navigation.path == original)
        #expect(navigation.selectedTab == .contacts)
    }

    @Test func modalProfileKeepsItsOwnBackStackAndChatFilesInTheSameFlow() async throws {
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let actor = UserID(uuid: UUID()), peer = UserID(uuid: UUID())
        let contacts = makeStore(dataSource: ContactsDataSourceFake(projections: [], hydratedProfiles: [:]), currentUserID: actor)
        let conversations = ConversationListStore(environment: .init(userID: actor.rawValue, projections: .init(dataSource: ProfileNavigationMessages())))
        let root = RootNavigationStore(), local = RootNavigationStore()
        root.select(.contacts)
        root.push(ContactsRoute.requests)
        let original = root.path
        let host = UIHostingController(rootView: UserProfileSheet(key: .init(userID: peer, context: .relationship), navigation: local)
            .environment(\.userInteractionContext, .init(contacts: contacts, conversations: conversations, navigation: root)))
        let window = UIWindow(windowScene: scene); window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func navigator(_ vc: UIViewController) -> UINavigationController? {
            if let nav = vc as? UINavigationController { return nav }
            return vc.children.lazy.compactMap { navigator($0) }.first
        }
        func waitForTitle(_ title: String?, depth: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if let nav = navigator(host), nav.viewControllers.count == depth,
                   (title == nil || nav.navigationBar.topItem?.title == title) { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("Profile flow did not display \(title) at depth \(depth)")
        }
        try await waitForTitle("用户资料", depth: 1)
        local.pushConversation(.room(.init(roomID: RoomID(uuid: UUID()))))
        try await waitForTitle("会话", depth: 2)
        #expect(root.path == original)
        local.popLast()
        try await waitForTitle("用户资料", depth: 1)
        #expect(root.path == original)
        #expect(root.selectedTab == .contacts)
    }

    @Test func openingAFriendConversationSelectsTheMessagesTabWithTheReturnedRoom() async throws {
        let currentUserID = try UserID("00000000-0000-0000-0000-000000000821")
        let friend = try makeIdentity(userID: "00000000-0000-0000-0000-000000000822", handle: "friend", displayName: "好友")
        let roomID = "00000000-0000-0000-0000-000000000823"
        let source = ContactsDataSourceFake(
            projections: [.init(userID: friend.userID, state: .accepted, requestedByUserID: currentUserID, updatedAt: .now, publicIdentity: friend)],
            hydratedProfiles: [:]
        )
        let opener = DirectConversationOpenerFake(roomID: roomID)
        let store = makeStore(dataSource: source, currentUserID: currentUserID, directConversationOpener: opener)
        let rootNavigation = RootNavigationStore()

        await store.refresh()
        let openedRoomID = await store.openConversation(with: try #require(store.friends.first))
        if let openedRoomID { rootNavigation.showConversation(roomID: openedRoomID) }

        #expect(await opener.openedUserIDs() == [friend.userID])
        #expect(rootNavigation.selectedTab == .conversations)
        #expect(rootNavigation.path.count == 1)
    }

    @Test(arguments: ["edit", "expiry", "background", "exit"])
    func discoveryResultCannotSubmitAfterInvalidation(kind: String) async throws {
        let actor = try UserID("00000000-0000-0000-0000-000000000811")
        let identity = try makeIdentity(userID: "00000000-0000-0000-0000-000000000812", handle: "target", displayName: "Target")
        let changer = SocialOperationManagerFake(accountID: actor)
        let store = makeStore(dataSource: ContactsDataSourceFake(projections: [], hydratedProfiles: [:]), currentUserID: actor,
            identityResolver: PublicIdentityResolverFake(identity: identity, actorUserID: actor), socialOperations: changer)
        store.addFriendHandle = "@target"
        await store.resolveAddFriend()
        let result = try #require(store.resolvedAddFriend)
        switch kind {
        case "edit": store.addFriendHandle = "@another"
        case "expiry": store.expireAddFriendResolution(at: result.deadline)
        case "exit": store.resetAddFriend()
        default: store.invalidateAddFriendResolution()
        }
        #expect(store.resolvedAddFriend == nil)
        #expect(store.addFriendExpiration == nil)
        await store.sendFriendRequest()
        #expect(await changer.actions().isEmpty)
    }

    @Test(arguments: [false, true])
    func replacementDiscoveryWaitsForNoncooperativeLookupAndRejectsItsLateResult(failingOld: Bool) async throws {
        let actor = try UserID("00000000-0000-0000-0000-000000000811")
        let oldIdentity = try makeIdentity(userID: "old", handle: "first", displayName: "Old name")
        let newIdentity = try makeIdentity(userID: "new", handle: "second", displayName: "New name")
        let resolver = DiscoveryResolverGate(actorUserID: actor, identities: [oldIdentity, newIdentity])
        var started = resolver.started.makeAsyncIterator()
        let store = makeStore(dataSource: ContactsDataSourceFake(projections: [], hydratedProfiles: [:]), currentUserID: actor,
            identityResolver: resolver)
        store.addFriendHandle = "first"
        let first = Task { await store.resolveAddFriend() }
        #expect(await started.next() == "first")
        store.addFriendHandle = "second"
        let second = Task { await store.resolveAddFriend() }
        #expect(store.resolvedAddFriend == nil)
        #expect(await resolver.activeCount == 1)
        await resolver.release(handle: "first", failing: failingOld)
        await first.value
        #expect(await started.next() == "second")
        #expect(store.resolvedAddFriend == nil)
        await resolver.release(handle: "second", failing: false)
        await second.value
        #expect(store.resolvedAddFriend?.identity == newIdentity)
        #expect(await resolver.maximumActive == 1)
    }

    @Test func cancelledDiscoveryDoesNotPublishEvenWhenTransportReturnsSuccess() async throws {
        let actor = try UserID("actor")
        let resolver = DiscoveryResolverGate(actorUserID: actor,
            identities: [try makeIdentity(userID: "target", handle: "target", displayName: "Target")])
        var started = resolver.started.makeAsyncIterator()
        let store = makeStore(dataSource: ContactsDataSourceFake(projections: [], hydratedProfiles: [:]), currentUserID: actor,
            identityResolver: resolver)
        store.addFriendHandle = "target"
        let task = Task { await store.resolveAddFriend() }
        #expect(await started.next() == "target")
        task.cancel()
        #expect(await resolver.activeCount == 1)
        await resolver.release(handle: "target", failing: false)
        await task.value
        #expect(store.addFriendState == .entering)
        #expect(store.resolvedAddFriend == nil)
    }

    @Test("启动时完整载入好友和申请，搜索与好友选择直接复用内存")
    func completeDirectoryAndIndependentSearch() async throws {
        let current = UserID(uuid: UUID())
        let local = try GRDBLocalSyncStore(databaseURL: FileManager.default.temporaryDirectory.appending(path: "im-directory-\(UUID()).sqlite"), installationBinding: .init(value: UUID()))
        var sequence: UInt64 = 0
        for (group, count) in [1000, 170, 180].enumerated() {
            sequence = try await seedContactGroup(local, current: current, group: group, range: 1...count, after: sequence)
        }
        let reads = try ContactReadFixture(local: local, current: current)
        let gate = ListWindowReadGate()
        let store = makeStore(dataSource: GatedContactDirectory(source: reads.source, gate: gate), currentUserID: current)
        await store.loadInitialLocalContent()
        #expect(store.friends.count == 1000)
        #expect(store.incomingRequestCount == 170)
        #expect(store.outgoingRequests.count == 180)
        let last = try #require(store.friends.last)
        #expect(store.item(userID: last.id)?.displayName == "Member 0 1")
        store.searchQuery = " ＭＥＭＢＥＲ 0 "
        #expect(store.filteredFriends.count == 1000)
        #expect(store.friends(matching: "MEMBER0X999").count == 1)
        #expect(store.filteredFriends.count == 1000)
        #expect(await gate.reads == 1)

        // 旧读取晚到时不能覆盖新增好友或当前搜索。
        await gate.arm()
        let old = Task { await store.refresh() }
        await gate.waitForRead()
        _ = try await seedContactGroup(local, current: current, group: 0, range: 1001...1001, after: sequence)
        store.searchQuery = "member0x1001"
        await store.refresh()
        await gate.release()
        await old.value
        #expect(store.friends.count == 1001)
        #expect(store.filteredFriends.map(\.displayName) == ["Member 0 1001"])
        await reads.close()
        try await local.close()
    }

    @Test("完整目录只补齐缺失资料")
    func directoryHydratesMissingProfile() async throws {
        let current = UserID(uuid: UUID())
        let local = try GRDBLocalSyncStore(databaseURL: FileManager.default.temporaryDirectory.appending(path: "im-earlier-profile-\(UUID().uuidString).sqlite"), installationBinding: .init(value: UUID()))
        _ = try await seedContactGroup(local, current: current, group: 0, range: 1...600, after: 0)
        let target = try UserID("00000000-0000-0000-0000-000000000600")
        let profile = try #require(try await local.profileView(userID: target))
        let reader = MissingContactProfileReader(profile: profile)
        let reads = try ContactReadFixture(local: local, current: current, reader: reader)
        let store = makeStore(dataSource: reads.source, currentUserID: current)
        await store.refresh()
        #expect(await reader.requests.isEmpty)
        try await local.markProfileUnavailable(userID: target)
        await store.refresh()
        #expect(store.friends.first?.userID == target)
        #expect(store.friends.first?.publicIdentity != nil)
        #expect(store.friends.count == 600)
        #expect(await reader.requests == [[ProfileViewLookupKey(userID: target, context: .relationship)]])
        #expect(try await local.profileView(userID: target) == profile)
        await reads.close()
        try await local.close()
    }

    @Test("production contact hydration shares leases, persists search content, and handles explicit revocation")
    func contactHydrationUsesSharedPresentations() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "im-contact-leases-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = UserID(uuid: UUID()), device = DeviceID(uuid: UUID())
        let local = try GRDBLocalSyncStore(databaseURL: root.appending(path: "store.sqlite"), installationBinding: .init(value: UUID()))
        _ = try await seedContactGroup(local, current: current, group: 0, range: 1...3, after: 0)
        let users = try (1...3).map { try UserID(String(format: "00000000-0000-0000-0000-%012d", $0)) }
        let views = try await local.profileViews(userIDs: users)
        for user in users { try await local.markProfileUnavailable(userID: user) }
        let remote = AuthorizedContactProjectionReader(actor: current, device: device, views: views)
        let presentations = ProfilePresentationRepository(actorUserID: current, deviceID: device, reader: remote)
        let reads = try ContactReadFixture(local: local, current: current, reader: ProfileProjectionReader(presentations: presentations))
        let store = makeStore(dataSource: reads.source, currentUserID: current)
        do {
            await store.refresh()
            #expect(store.state == .loaded)
            #expect(store.friends.count == 3)
            #expect(store.friends.allSatisfy { $0.publicIdentity != nil })
            #expect(await remote.requests.count == 1)
            #expect(await remote.requests.flatMap { $0 }.allSatisfy { $0.context == .relationship })
            let page = await presentations.activate()
            #expect(await presentations.cachedSnapshot(for: .init(userID: users[0], context: .relationship), activation: page) == nil)
            await presentations.deactivate(page)
            store.searchQuery = "Member 0 1"
            #expect(store.filteredFriends.map(\.userID) == [users[0]])
            store.searchQuery = ""
            await remote.revoke()
            await store.refresh(revalidateProfiles: true)
            #expect(store.friends.allSatisfy { $0.publicIdentity == nil })
            #expect(try await local.profileViews(userIDs: users).isEmpty)
            await reads.close(); await presentations.close(); try await local.close()
        } catch { await reads.close(); await presentations.close(); try? await local.close(); throw error }
    }

    @Test("relationship revocation cancels a slow profile read before applying the latest SQLite window")
    func urgentRevocationCancelsProfileHydration() async throws {
        let current = UserID(uuid: UUID())
        let local = try GRDBLocalSyncStore(databaseURL: FileManager.default.temporaryDirectory.appending(path: "im-contact-revoke-refresh-\(UUID().uuidString).sqlite"), installationBinding: .init(value: UUID()))
        _ = try await seedContactGroup(local, current: current, group: 0, range: 1...1, after: 0)
        let reader = CancellableContactProfileReader()
        let reads = try ContactReadFixture(local: local, current: current, reader: reader)
        let notifier = ProjectionChangeNotifier(localStore: local)
        let store = makeStore(dataSource: reads.source, currentUserID: current, projectionChangeNotifier: notifier)
        await store.refresh()
        let target = try #require(store.friends.first?.userID)
        try await local.markProfileUnavailable(userID: target)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await store.observeProjectionChanges() }
            await reader.waitForRequest()
            #expect(store.friends.count == 1)
            let record = try ClientSyncRecord(sequence: 2, sourceEventID: .init(UUID().uuidString), projectionKind: "relationship",
                payload: testPersonalSyncPayloadData(projectionKind: "relationship", ["target_user_id": target.rawValue, "state": "none", "updated_at_ms": 1_750_100_000_000]))
            _ = try await local.apply(.init(generation: 1, records: [record], nextSyncToken: .init("revoked"), receipt: .init("revoked-receipt"), hasMore: false, capabilityProfile: "base"))
            await reader.waitForCancellation()
            try await waitForContactLayout { store.state == .loaded && store.friends.isEmpty }
            #expect(store.feedback == nil)
            #expect(await reader.requestCount == 1)
            #expect(try await local.profileView(userID: target) == nil)
            group.cancelAll()
        }
        await reads.close()
        try await local.close()
    }

    @Test func actualFriendAndRequestListsRestoreVisibleRows() async throws {
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let current = UserID(uuid: UUID())
        let local = try GRDBLocalSyncStore(databaseURL: FileManager.default.temporaryDirectory.appending(path: "im-contact-layout-\(UUID().uuidString).sqlite"), installationBinding: .init(value: UUID()))
        var sequence: UInt64 = 0
        for (group, count) in [450, 250, 250].enumerated() {
            sequence = try await seedContactGroup(local, current: current, group: group, range: 1...count, after: sequence)
        }
        let reads = try ContactReadFixture(local: local, current: current)
        let store = makeStore(dataSource: reads.source, currentUserID: current)
        await store.refresh()
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let host = UIHostingController(rootView: AnyView(ContactsRootView(store: store, rootNavigation: .init())))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        try await waitForContactLayout { store.friendsViewport.anchorID.map(store.friendsViewport.containsVisibleRow) == true }
        func hasRefreshControl(_ view: UIView) -> Bool {
            if let scroll = view as? UIScrollView, scroll.refreshControl != nil { return true }
            return view.subviews.contains { hasRefreshControl($0) }
        }
        #expect(!hasRefreshControl(host.view))
        do {
            let last = try #require(store.friends.last?.id)
            store.friendsViewport.restore(to: last)
            do {
                try await waitForContactLayout { store.friendsViewport.restoration == nil && store.friendsViewport.containsVisibleRow(last) }
            } catch {
                Issue.record("friend restore target=\(last), pending=\(String(describing: store.friendsViewport.restoration)), current=\(String(describing: store.friendsViewport.anchorID)), layout=\(store.friendsViewport.layoutDescription(for: last))")
                throw error
            }
        }
        _ = try await seedContactGroup(local, current: current, group: 0, range: 501...650, after: sequence)
        let friendAnchor = try #require(store.friendsViewport.anchorID)
        #expect(store.friendsViewport.containsVisibleRow(friendAnchor))
        await store.refresh()
        let requestedAnchor = store.friendsViewport.restoration?.itemID
        do { try await waitForContactLayout { store.friendsViewport.restoration == nil && store.friendsViewport.containsVisibleRow(friendAnchor) } }
        catch {
            Issue.record("contact refresh state=\(store.state), feedback=\(String(describing: store.feedback)), count=\(store.filteredFriends.count), target=\(friendAnchor), requested=\(String(describing: requestedAnchor)), current=\(String(describing: store.friendsViewport.anchorID)), layout=\(store.friendsViewport.layoutDescription(for: friendAnchor))")
            throw error
        }
        #expect(store.friends.count == 600)

        host.rootView = AnyView(NavigationStack { FriendRequestsView(store: store) })
        try await waitForContactLayout { store.requestsViewport.anchorID.map(store.requestsViewport.containsVisibleRow) == true }
        for incoming in [true, false] {
            let last = try #require((incoming ? store.incomingRequests : store.outgoingRequests).last?.id)
            store.requestsViewport.restore(to: last)
            try await waitForContactLayout { store.requestsViewport.restoration == nil && store.requestsViewport.containsVisibleRow(last) }
        }
        let requestAnchor = try #require(store.requestsViewport.anchorID)
        await store.refresh()
        try await waitForContactLayout { store.requestsViewport.restoration == nil && store.requestsViewport.containsVisibleRow(requestAnchor) }
        #expect(store.incomingRequests.count == 250 && store.outgoingRequests.count == 250)
        #expect(store.incomingRequestCount == 250)
        window.isHidden = true
        window.rootViewController = nil
        await Task.yield()
        await reads.close()
        try await local.close()
    }

    private enum ContactLayoutError: Error { case timedOut(line: Int) }
    private func waitForContactLayout(line: Int = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ContactLayoutError.timedOut(line: line)
    }

    private func seedContactGroup(_ local: GRDBLocalSyncStore, current: UserID, group: Int, range: ClosedRange<Int>, after sequence: UInt64) async throws -> UInt64 {
        var next = sequence
        let revision = try #require(ProfileRevision(rawValue: 1))
        for start in stride(from: range.lowerBound, through: range.upperBound, by: 100) {
            var records: [ClientSyncRecord] = []
            var profiles: [ProfileViewLookupResult] = []
            for index in start...min(start + 99, range.upperBound) {
                let identity = try makeIdentity(userID: String(format: "00000000-0000-0000-0000-%012d", group * 10_000 + index), handle: "member\(group)x\(index)", displayName: "Member \(group) \(index)")
                var payload: [String: Any] = ["target_user_id": identity.userID.rawValue, "state": group == 0 ? "accepted" : "pending", "updated_at_ms": 1_750_000_000_000 + index * 1_000]
                if group != 0 { payload["requested_by_user_id"] = group == 1 ? identity.userID.rawValue : current.rawValue }
                next += 1
                records.append(try .init(sequence: next, sourceEventID: .init(UUID().uuidString), projectionKind: "relationship", payload: testPersonalSyncPayloadData(projectionKind: "relationship", payload)))
                profiles.append(.profile(key: .init(userID: identity.userID, context: .relationship), view: try .init(userID: identity.userID, publicIdentity: identity, avatar: nil, state: .active, revision: revision, visibilityRevision: revision)))
            }
            _ = try await local.apply(.init(generation: 1, records: records, nextSyncToken: .init("seed-\(next)"), receipt: .init("receipt-\(next)"), hasMore: false, capabilityProfile: "base"))
            try await local.applyProfileViewResults(profiles)
        }
        return next
    }

    private func makeStore(
        dataSource: any ContactsReading,
        currentUserID: UserID,
        identityResolver: any PublicIdentityPresentationResolving = PublicIdentityResolverFake(identity: nil),
        socialOperations: (any SocialOperationManaging)? = nil,
        directConversationOpener: any DirectConversationOpening = DirectConversationOpenerFake(roomID: "00000000-0000-0000-0000-000000000899"),
        projectionChangeNotifier: ProjectionChangeNotifier? = nil
    ) -> ContactsStore {
        ContactsStore(
            dataSource: dataSource,
            identityResolver: identityResolver,
            socialOperations: socialOperations ?? SocialOperationManagerFake(accountID: currentUserID),
            directConversationOpener: directConversationOpener,
            currentUserID: currentUserID,
            projectionChangeNotifier: projectionChangeNotifier
        )
    }

    private func makeIdentity(userID: String, handle: String, displayName: String) throws -> PublicIdentity {
        try .init(userID: .init(userID), handle: .init(handle), displayName: displayName, accountKind: .regular)
    }
}

private struct ContactReadFixture {
    let source: ContactsDataSource
    private let contacts: ContactService
    private let profiles: ProfileRepository

    init(local: GRDBLocalSyncStore, current: UserID, reader: any ProfileViewReading = ContactWindowProfileReader()) throws {
        let baseURL = URL(string: "https://contacts.invalid")!
        let http = UnusedContactHTTP()
        let social = try HTTPSocialOperationClient(baseURL: baseURL, credentials: http, transport: http)
        let direct = try HTTPDirectRoomOperationClient(baseURL: baseURL, credentials: http, transport: http)
        let directory = try HTTPPublicIdentityDirectory(endpoint: baseURL, actorUserID: current, credentials: http, transport: http)
        contacts = .init(accountID: current, store: local,
            social: .init(accountID: current, store: local, client: social),
            direct: .init(accountID: current, store: local, client: direct), directory: directory)
        profiles = .init(store: local, reader: reader)
        source = .init(contacts: contacts, profiles: profiles)
    }

    func close() async {
        await contacts.close()
        await profiles.close()
    }
}

private struct UnusedContactHTTP: ClientPushEndpointCredentialProvider, ClientMediaEdgeCredentialProvider,
    ClientPushEndpointHTTPTransport, ClientMediaEdgeHTTPTransport {
    func pushEndpointCredentials() throws -> ClientPushEndpointCredentials { throw URLError(.notConnectedToInternet) }
    func mediaEdgeCredentials() throws -> ClientMediaEdgeCredentials { throw URLError(.notConnectedToInternet) }
    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
}

private struct ContactWindowProfileReader: ProfileViewReading {
    func readProfileViews(_ keys: [ProfileViewLookupKey]) async throws -> [ProfileViewLookupResult] {
        Issue.record("window fixture already has all authorized profiles")
        return keys.map { .unavailable(key: $0) }
    }
}

private actor ContactsDataSourceFake: ContactsReading {
    private var projections: [ContactProjection]
    private let hydratedProfiles: [UserID: PublicIdentity]
    private var requests: [[UserID]] = []
    private var readFailure: HTTPFailure?
    func setReadFailure(_ failure: HTTPFailure?) { readFailure = failure }

    init(projections: [ContactProjection], hydratedProfiles: [UserID: PublicIdentity]) {
        self.projections = projections
        self.hydratedProfiles = hydratedProfiles
    }

    func directory() async throws -> [ContactProjection] {
        if let readFailure { throw readFailure }
        return projections.sorted { lhs, rhs in
            lhs.updatedAt == rhs.updatedAt ? lhs.userID < rhs.userID : lhs.updatedAt > rhs.updatedAt
        }
    }

    func hydrateRelationshipProfiles(for userIDs: [UserID]) async throws {
        requests.append(userIDs)
        projections = projections.map { projection in
            guard projection.publicIdentity == nil, let identity = hydratedProfiles[projection.userID] else {
                return projection
            }
            return .init(
                userID: projection.userID,
                state: projection.state,
                requestedByUserID: projection.requestedByUserID,
                updatedAt: projection.updatedAt,
                publicIdentity: identity
            )
        }
    }

    func hydratedRequests() -> [[UserID]] { requests }
}

private actor PublicIdentityResolverFake: PublicIdentityPresentationResolving {
    private let identity: PublicIdentity?
    private let actorUserID: UserID?

    init(identity: PublicIdentity?, actorUserID: UserID? = nil) {
        self.identity = identity
        self.actorUserID = actorUserID
    }

    func resolveForPresentation(handle _: String) async throws -> PublicIdentityLookupSnapshot {
        guard let identity, let actorUserID else { throw PublicIdentityValidationError.invalidHandle }
        let now = Date(), instant = ContinuousClock.now
        return try .init(resolution: .init(identity: identity, actorUserID: actorUserID,
            deviceID: .init("00000000-0000-0000-0000-000000000901"), observedAt: now,
            validUntil: now.addingTimeInterval(60), serverNow: now), requestStartedAt: instant, responseReceivedAt: instant)
    }
}

private actor DiscoveryResolverGate: PublicIdentityPresentationResolving {
    nonisolated let started: AsyncStream<String>
    private let startedContinuation: AsyncStream<String>.Continuation
    private let actorUserID: UserID
    private let identities: [String: PublicIdentity]
    private var pending: [String: CheckedContinuation<PublicIdentityLookupSnapshot, any Error>] = [:]
    private(set) var maximumActive = 0
    var activeCount: Int { pending.count }
    init(actorUserID: UserID, identities: [PublicIdentity]) {
        self.actorUserID = actorUserID
        self.identities = Dictionary(uniqueKeysWithValues: identities.map { ($0.handle.rawValue, $0) })
        let events = AsyncStream<String>.makeStream()
        started = events.stream; startedContinuation = events.continuation
    }
    func resolveForPresentation(handle: String) async throws -> PublicIdentityLookupSnapshot {
        try await withCheckedThrowingContinuation { continuation in
            pending[handle] = continuation
            maximumActive = max(maximumActive, pending.count)
            startedContinuation.yield(handle)
        }
    }
    func release(handle: String, failing: Bool) {
        guard let continuation = pending.removeValue(forKey: handle), let identity = identities[handle] else {
            Issue.record("unexpected release"); return
        }
        do {
            if failing { throw PublicIdentityDirectoryClientError.notFound }
            let now = Date(), instant = ContinuousClock.now
            continuation.resume(returning: try .init(resolution: .init(identity: identity, actorUserID: actorUserID,
                deviceID: .init("device"), observedAt: now, validUntil: now.addingTimeInterval(60), serverNow: now),
                requestStartedAt: instant, responseReceivedAt: instant))
        } catch { continuation.resume(throwing: error) }
    }
}

private actor AuthorizedContactProjectionReader: ProfilePresentationReading {
    let actor: UserID, device: DeviceID, views: [UserID: ProfileView]
    private(set) var requests: [[ProfileViewLookupKey]] = []
    private var revoked = false
    init(actor: UserID, device: DeviceID, views: [UserID: ProfileView]) {
        self.actor = actor; self.device = device; self.views = views
    }
    func revoke() { revoked = true }
    func readPresentations(_ keys: [ProfileViewLookupKey]) throws -> ProfilePresentationBatch {
        requests.append(keys)
        let now = Date()
        if revoked { return .init(presentations: [:], unavailable: Set(keys), serverNow: now) }
        var results: [ProfileViewLookupKey: AuthorizedProfilePresentation] = [:]
        for key in keys {
            #expect(key.context == .relationship)
            let view = try #require(views[key.userID])
            results[key] = try .init(view: view, lease: .init(actorUserID: actor, deviceID: device, key: key,
                profileRevision: view.revision, visibilityRevision: view.visibilityRevision, contextRevision: 1,
                observedAt: now, validUntil: now.addingTimeInterval(300)))
        }
        return .init(presentations: results, unavailable: [], serverNow: now)
    }
}

actor SocialOperationManagerFake: SocialOperationManaging {
    struct Proposal: Equatable, Sendable {
        let action: SocialOperationAction
        let target: UserID
    }

    private let accountID: UserID
    private let loadBaseline: (@Sendable (UserID) async throws -> SocialOperationSnapshot)?
    private var recordedActions: [SocialOperationAction] = []
    private var recordedProposals: [Proposal] = []
    private var pendingProposals: [UUID: Proposal] = [:]

    init(accountID: UserID,
         loadBaseline: (@Sendable (UserID) async throws -> SocialOperationSnapshot)? = nil) {
        self.accountID = accountID
        self.loadBaseline = loadBaseline
    }

    func socialBaseline(target: UserID) async throws -> SocialOperationSnapshot {
        if let loadBaseline { return try await loadBaseline(target) }
        return try .init(actorUserID: accountID, targetUserID: target, relationshipState: .none,
                         requestedByUserID: nil, relationshipRevision: 0, isBlocked: false, blockRevision: 0)
    }

    func enqueueSocial(action: SocialOperationAction, snapshot: SocialOperationSnapshot) async throws {
        recordedActions.append(action)
    }

    func saveSocialProposal(action: SocialOperationAction, target: UserID) async throws -> UUID {
        let id = UUID()
        let proposal = Proposal(action: action, target: target)
        recordedProposals.append(proposal)
        pendingProposals[id] = proposal
        return id
    }

    func confirmSocialProposal(id: UUID, snapshot: SocialOperationSnapshot) async throws {
        guard let proposal = pendingProposals.removeValue(forKey: id), proposal.target == snapshot.targetUserID else {
            throw OperationWorkError.invalidRecord
        }
        try await enqueueSocial(action: proposal.action, snapshot: snapshot)
    }

    func discardSocialProposal(id: UUID) async throws { pendingProposals.removeValue(forKey: id) }
    func socialProposals() async -> AsyncThrowingStream<[SocialOperationProposal], any Error> { .init { $0.finish() } }
    func socialUpdates() async -> AsyncThrowingStream<[SocialOperationPending], any Error> { .init { $0.finish() } }
    func resumeSocialConfirmation(workID: UUID) async throws { }
    func actions() -> [SocialOperationAction] { recordedActions }
    func proposals() -> [Proposal] { recordedProposals }
}

private actor DirectConversationOpenerFake: DirectConversationOpening {
    private let roomID: String
    private var users: [UserID] = []

    init(roomID: String) {
        self.roomID = roomID
    }

    func openConversation(with publicIdentity: PublicIdentity) async throws -> String {
        users.append(publicIdentity.userID)
        return roomID
    }

    func openedUserIDs() -> [UserID] { users }
}

private actor MissingContactProfileReader: ProfileViewReading {
    let profile: ProfileView
    private(set) var requests: [[ProfileViewLookupKey]] = []
    init(profile: ProfileView) { self.profile = profile }
    func readProfileViews(_ keys: [ProfileViewLookupKey]) async throws -> [ProfileViewLookupResult] {
        requests.append(keys)
        return keys.map { key in
            if key.userID == profile.userID { return .profile(key: key, view: profile) }
            Issue.record("unexpected profile hydration outside the directory fixture")
            return .unavailable(key: key)
        }
    }
}

private actor CancellableContactProfileReader: ProfileViewReading {
    private(set) var requestCount = 0
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []
    private var pending: CheckedContinuation<[ProfileViewLookupResult], any Error>?
    private var wasCancelled = false

    func readProfileViews(_ keys: [ProfileViewLookupKey]) async throws -> [ProfileViewLookupResult] {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                requestCount += 1
                pending = continuation
                for waiter in requestWaiters { waiter.resume() }
                requestWaiters.removeAll()
                if Task.isCancelled { cancel() }
            }
        }, onCancel: { Task { await self.cancel() } })
    }
    private func cancel() {
        guard let pending else { return }
        self.pending = nil
        wasCancelled = true
        // URLSession may return URLError.cancelled, not CancellationError.
        pending.resume(throwing: URLError(.cancelled))
        for waiter in cancellationWaiters { waiter.resume() }
        cancellationWaiters.removeAll()
    }
    func waitForRequest() async {
        guard pending == nil else { return }
        await withCheckedContinuation { requestWaiters.append($0) }
    }
    func waitForCancellation() async {
        guard !wasCancelled else { return }
        await withCheckedContinuation { cancellationWaiters.append($0) }
    }
}

private struct ProfileNavigationMessages: ConversationDataSource {
    func conversationSummaryPage(for userID: String, isArchived: Bool, before cursor: ClientConversationListCursor?, limit: Int) async throws -> ConversationListPage { .init(items: [], nextCursor: nil) }
    func timelinePage(in roomID: String, for userID: String, before cursor: ConversationTimelineCursor?, limit: Int) async throws -> ConversationTimelinePage { .init(items: [], olderCursor: nil) }
    func timelineWindow(in roomID: String, for userID: String, around messageID: String, before: Int, after: Int) async throws -> ConversationTimelineLocation { .unavailable }
}
