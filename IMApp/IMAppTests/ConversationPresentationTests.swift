import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
import SwiftUI
@testable import IMApp

@MainActor
@Suite("Conversation selector presentation boundaries")
struct ConversationPresentationTests {
    @Test("收到已读回执后时间栏宽高保持不变")
    func readReceiptKeepsLayoutStable() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for size in [DynamicTypeSize.large, .accessibility3] {
            func measure(read: Bool) -> CGSize {
                let message = ConversationMessageItem(id: "receipt", revision: 1, text: "你好",
                    createdAt: date, isOutgoing: true, isWithdrawn: false, isReadByPeer: read)
                let view = MessageTimestamp(message: message)
                    .environment(\.locale, Locale(identifier: "zh_CN"))
                    .dynamicTypeSize(size)
                    .fixedSize()
                return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 320, height: 200))
            }
            let unread = measure(read: false)
            #expect(unread.height > 0)
            #expect(measure(read: true) == unread)
        }
    }

    @Test("terminal opening receipts are history; unresolved work is one row per peer")
    func privateChatRequestRows() throws {
        let peer = UserID(uuid: UUID())
        let history = try (1...4).map { try directRequest(peer: peer, sequence: Int64($0), finished: true) }
        let older = try directRequest(peer: peer, sequence: 5)
        let latest = try directRequest(peer: peer, sequence: 6)
        #expect(ConversationListStore.pendingDirectRequests(history, conversations: []).isEmpty)
        #expect(ConversationListStore.pendingDirectRequests(history + [older, latest], conversations: []).map(\.work.id) == [latest.work.id])
        let conversation = ConversationListItem(id: RoomID(uuid: UUID()).rawValue, title: "", preview: "", lastActivity: .now,
            isOutgoing: false, kind: .direct(accountKind: .regular), presentationKey: .init(userID: peer, context: .directConversation))
        #expect(ConversationListStore.pendingDirectRequests([latest], conversations: [conversation]).isEmpty)
    }

    @Test("repeated completed requests recover one authorized room instead of creating receipt rows")
    func completedRequestsDiscoverOneRoom() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "receipt-list-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try GRDBLocalSyncStore(databaseURL: root.appending(path: "store.sqlite"), installationBinding: .init(value: UUID()))
        let requests = DiscoveryRequests()
        let source = GRDBConversationDataSource(localStore: local, requestLatestVisible: { await requests.record($0) })
        let store = ConversationListStore(environment: .init(userID: UserID(uuid: UUID()).rawValue, projections: .init(dataSource: source)))
        let peer = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let history = try (1...4).map { try directRequest(peer: peer, sequence: Int64($0), finished: true, room: room) }
        await store.updateDirectConversationRequests(history)
        await store.updateDirectConversationRequests(history)
        #expect(await requests.rooms == [room])
        #expect(store.pendingDirectConversationRequests.isEmpty)
        // A historical receipt alone must not restore room access or a list row.
        #expect(store.items.isEmpty)
        try await local.close()
    }

    private func directRequest(peer: UserID, sequence: Int64, finished: Bool = false, room: RoomID = .init(uuid: UUID())) throws -> DirectRoomPending {
        let command = try DirectRoomOperationCommand(actorUserID: .init(uuid: UUID()), operationID: .init(uuid: UUID()),
            targetUserID: peer, firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)
        let identity = try command.identity, fingerprint = try command.fingerprint
        let work = OperationWork(id: UUID(), intentID: UUID(), identity: identity, fingerprint: fingerprint,
            orderingKey: "test", localSequence: sequence, execution: finished ? .committed : .prepared,
            scheduling: finished ? .finished : .waitingForNetwork, submissionStarted: finished,
            attemptCount: 0, submissionRoundAttempts: 0, reconciliationRoundAttempts: 0,
            submissionRoundDeadline: nil, reconciliationRoundDeadline: nil, nextAction: .submit,
            nextActionAt: .now, admissionDeadline: nil, lastErrorCode: nil, revision: 1)
        let receipt = finished ? try DirectRoomOperationReceipt(identity: identity, fingerprint: fingerprint,
            outcome: .opened(roomID: room, createdAtMilliseconds: 1_750_000_000_000), resolvedAtMilliseconds: 1_750_000_000_001) : nil
        return .init(work: work, command: command, receipt: receipt)
    }

    @Test("opening chat replaces a pushed contact route without a mounted tab observer")
    func contactToChatNavigation() throws {
        let navigation = RootNavigationStore()
        navigation.select(.contacts)
        navigation.push(ContactsRoute.requests)
        navigation.push(ContactsRoute.contact(UserID(uuid: UUID())))
        let room = RoomID(uuid: UUID())
        navigation.showConversation(roomID: room)
        var expected = NavigationPath()
        expected.append(ConversationRoute(roomID: room))
        #expect(navigation.selectedTab == .conversations)
        #expect(navigation.path == expected)
        navigation.popLast()
        #expect(navigation.path.isEmpty)
    }

    @Test("opening another chat replaces the previous chat and preserves a message target")
    func replaceConversationDestination() {
        let navigation = RootNavigationStore()
        navigation.showConversation(roomID: RoomID(uuid: UUID()))
        let room = RoomID(uuid: UUID())
        navigation.showConversation(roomID: room, messageID: try? MessageID("target-message"))
        var expected = NavigationPath()
        expected.append(ConversationRoute(roomID: room, messageID: try? MessageID("target-message")))
        #expect(navigation.path == expected)
    }

    @Test("收藏列表仅按快照读取，未加载原会话时仍能保留相同来源的两份内容")
    func favoriteSnapshotsWithoutConversation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "favorite-display-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try GRDBLocalSyncStore(databaseURL: root.appending(path: "store.sqlite"), installationBinding: .init(value: UUID()))
        let source = FavoriteSource(roomID: .init(uuid: UUID()), messageID: .init(uuid: UUID()), revision: 1)
        let items = (1...2).map { tick in
            FavoriteSnapshot(id: UUID(), source: source, senderName: "原昵称", sourceName: "旧会话名",
                text: "相同的正文", entities: [], attachments: [], messageTimeMS: 1, savedAtMS: Int64(tick))
        }
        let records = try items.enumerated().map { (index, item) in
            try ClientSyncRecord(sequence: UInt64(index + 1), sourceEventID: .init(uuid: UUID()),
                projectionKind: "favorite_snapshot", payload: testFavoriteSnapshotPayloadData(FavoriteSnapshotChange(id: item.id, snapshot: item)))
        }
        _ = try await local.apply(.init(generation: 1, records: records, nextSyncToken: .init("favorites"),
            receipt: .init("favorites"), hasMore: false, capabilityProfile: "base"))
        let list = ConversationListStore(environment: .init(userID: UserID(uuid: UUID()).rawValue,
            projections: .init(dataSource: GRDBConversationDataSource(localStore: local,
                requestLatestVisible: { _ in Issue.record("收藏不应加载原消息") }))))
        await list.loadFavorites()
        #expect(list.favoriteMessages.map(\.snapshot) == Array(items.reversed()))

        // A different device adds a full page while an older detail remains open.
        let more = try (3...52).map { tick in
            let value = FavoriteSnapshot(id: UUID(), source: source, senderName: "发送者", sourceName: "来源",
                text: "另一份", entities: [], attachments: [], messageTimeMS: 1, savedAtMS: Int64(tick))
            return try ClientSyncRecord(sequence: UInt64(tick), sourceEventID: .init(uuid: UUID()),
                projectionKind: "favorite_snapshot", payload: testFavoriteSnapshotPayloadData(FavoriteSnapshotChange(id: value.id, snapshot: value)))
        }
        _ = try await local.apply(.init(generation: 1, records: more, nextSyncToken: .init("next"),
            receipt: .init("next"), hasMore: false, capabilityProfile: "base"))
        await list.loadFavorites()
        #expect(list.favoriteMessages.count == 50)
        #expect(!list.favoriteMessages.contains { $0.snapshot.id == items[0].id })
        #expect(try await list.favorite(id: items[0].id)?.snapshot == items[0])
        #expect(list.items.isEmpty)
        try await local.close()
    }

    @Test("search routing and forward targets use identity keys rather than cached private titles")
    func productionProjectionLabels() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "selector-labels-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let actor = UserID(uuid: UUID()), peer = UserID(uuid: UUID()), direct = RoomID(uuid: UUID()), group = RoomID(uuid: UUID())
        let local = try GRDBLocalSyncStore(databaseURL: root.appending(path: "store.sqlite"), installationBinding: .init(value: UUID()))
        do {
            let message = MessageID(uuid: UUID())
            let payloads: [(String, [String: Any])] = [
                ("direct_room_profile", ["room_id": direct.rawValue, "target_user_id": peer.rawValue,
                    "public_handle": "private_peer", "display_name": "Cached name must not display", "account_kind": "regular",
                    "revision": 1, "room_created_at_ms": 1_750_000_000_000, "updated_at_ms": 1_750_000_000_000]),
                ("room", ["event_type": "room.created", "room_id": group.rawValue, "title": "Group",
                    "owner_user_id": actor.rawValue, "membership_revision": 1, "capacity_class": "standard", "created_at_ms": 1_750_000_000_000]),
                ("message", ["event_type": "message.accepted", "room_id": direct.rawValue, "message_id": message.rawValue,
                    "sender_user_id": peer.rawValue, "room_sequence": 1, "timeline_sequence": 1, "message_revision": 1,
                    "text": "Favorite message", "server_created_at_ms": 1_750_000_000_000])
            ]
            let records = try payloads.prefix(2).enumerated().map { index, entry in
                try ClientSyncRecord(sequence: UInt64(index + 1), sourceEventID: .init(uuid: UUID()),
                    projectionKind: entry.0, payload: testPersonalSyncPayloadData(projectionKind: entry.0, entry.1))
            }
            _ = try await local.apply(.init(generation: 1, records: records, nextSyncToken: .init("selectors-metadata"),
                receipt: .init("selectors-metadata"), hasMore: false, capabilityProfile: "base"))
            let roomMessage = try ClientGroupEvent(sourceEventID: .init(uuid: UUID()), roomSequence: 1,
                projectionKind: "message", payload: testRoomEventPayloadData(payloads[2].1))
            _ = try await local.applyGroupEventPage(.init(roomID: direct, events: [roomMessage], nextRoomSequence: 1, hasMore: false))
            let source = GRDBConversationDataSource(localStore: local, requestLatestVisible: { _ in })
            let key = ProfileViewLookupKey(userID: peer, context: .directConversation)
            #expect(try await source.searchConversationContext(roomID: direct) == .direct(peerUserID: peer))
            let store = ConversationListStore(environment: .init(userID: actor.rawValue, projections: .init(dataSource: source)))
            await store.refresh()
            #expect(store.detailStore(for: group.rawValue).forwardTargets == [.init(roomID: direct.rawValue, label: .profile(key))])
            #expect(store.detailStore(for: direct.rawValue).forwardTargets == [.init(roomID: group.rawValue, label: .group("Group"))])
            let unknown = ConversationListItem(id: "unknown", title: "Must not escape", preview: "", lastActivity: .now,
                isOutgoing: false, kind: .unknown, presentationKey: key)
            #expect(ConversationLabel(item: unknown) == .unavailable)
            let wrong = ConversationListItem(id: direct.rawValue, title: "Must not escape", preview: "", lastActivity: .now,
                isOutgoing: false, kind: .direct(accountKind: .regular), presentationKey: .init(userID: peer, context: .room(group)))
            #expect(ConversationLabel(item: wrong) == .unavailable)
            try await local.close()
        } catch { try? await local.close(); throw error }
    }
}

private actor DiscoveryRequests {
    private(set) var rooms: [RoomID] = []
    func record(_ values: [RoomID]) { rooms.append(contentsOf: values) }
}
