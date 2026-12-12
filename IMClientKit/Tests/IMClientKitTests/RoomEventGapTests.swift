import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing

struct RoomEventGapTests {

    private static func makeStore() throws -> GRDBLocalSyncStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("im-gap-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try GRDBLocalSyncStore(
            databaseURL: dir.appendingPathComponent("sync.sqlite"),
            installationBinding: .init(value: UUID()),
            userID: .init(uuid: UUID())
        )
    }

    private static func makeMessageEvent(roomID: RoomID, senderID: UserID, seq: UInt64, text: String,
                                         timeline: UInt64? = nil) throws -> ClientGroupEvent {
        let messageID = UUID().uuidString.lowercased()
        let eventID = try EventID(UUID().uuidString.lowercased())
        let json: [String: Any] = [
            "event_type": "message.accepted",
            "message_id": messageID,
            "room_id": roomID.rawValue,
            "room_sequence": seq,
            "timeline_sequence": timeline ?? seq,
            "sender_user_id": senderID.rawValue,
            "text": text,
            "media_ids": [],
            "media_presentations": [],
            "mention_user_ids": [],
            "mentions_everyone": false,
            "entities": [],
            "message_revision": 1,
            "server_created_at_ms": Int64(seq * 1000)
        ]
        let payload = try testRoomEventPayloadData(json)
        return try ClientGroupEvent(
            sourceEventID: eventID,
            roomSequence: seq,
            projectionKind: "message",
            payload: payload
        )
    }

    @Test("倒序尾部拉取登记空洞、按需收缩并在填平后推进权威连续游标")
    func tailPullCreatesShrinksAndClosesGap() async throws {
        let store = try Self.makeStore()
        let roomID = try RoomID(UUID().uuidString.lowercased())
        let senderID = try UserID(UUID().uuidString.lowercased())

        // 初始连续游标推进到 10
        let initialEvents = try (1...10).map { try Self.makeMessageEvent(roomID: roomID, senderID: senderID, seq: UInt64($0), text: "init-\($0)") }
        _ = try await store.applyGroupEventPage(try ClientGroupEventPage(
            roomID: roomID,
            events: initialEvents,
            nextRoomSequence: 10,
            hasMore: false
        ))
        #expect(try await store.groupEventCursor(roomID: roomID) == 10)
        #expect(try await store.roomEventGaps(roomID: roomID).isEmpty)

        // 1-RTT 跳到尾部 [91...100]：应产生空洞 [11, 90]，连续游标保持 10，尾部游标 100
        let tailEvents = try (91...100).map { try Self.makeMessageEvent(roomID: roomID, senderID: senderID, seq: UInt64($0), text: "tail-\($0)") }
        let r1 = try await store.applyGroupEventTailPage(try ClientGroupEventTailPage(
            roomID: roomID,
            events: tailEvents,
            oldestReturnedSequence: 91,
            newestReturnedSequence: 100,
            headRoomSequence: 100,
            hasOlder: true
        ))
        #expect(r1.appliedEventCount == 10)
        #expect(r1.remainingGaps == [RoomEventGap(startSequence: 11, endSequence: 90)])
        #expect(r1.appliedContinuousCursor == 10)
        #expect(r1.tailAppliedCursor == 100)
        #expect(try await store.groupEventCursor(roomID: roomID) == 10)
        #expect(try await store.roomEventTailCursor(roomID: roomID) == 100)
        #expect(try await store.effectiveAppliedRoomSequence(roomID: roomID) == 100)

        // 上滑补洞拉取 [51...90]：空洞收缩为 [11, 50]
        let midEvents = try (51...90).map { try Self.makeMessageEvent(roomID: roomID, senderID: senderID, seq: UInt64($0), text: "mid-\($0)") }
        let r2 = try await store.applyGroupEventTailPage(try ClientGroupEventTailPage(
            roomID: roomID,
            events: midEvents,
            oldestReturnedSequence: 51,
            newestReturnedSequence: 90,
            headRoomSequence: 100,
            hasOlder: true
        ))
        #expect(r2.appliedEventCount == 40)
        #expect(r2.remainingGaps == [RoomEventGap(startSequence: 11, endSequence: 50)])
        #expect(try await store.groupEventCursor(roomID: roomID) == 10)

        // 补齐最后一段 [11...50]：空洞清空，权威连续游标自动推进到 100，临时尾部游标清理
        let fillEvents = try (11...50).map { try Self.makeMessageEvent(roomID: roomID, senderID: senderID, seq: UInt64($0), text: "fill-\($0)") }
        let r3 = try await store.applyGroupEventTailPage(try ClientGroupEventTailPage(
            roomID: roomID,
            events: fillEvents,
            oldestReturnedSequence: 11,
            newestReturnedSequence: 50,
            headRoomSequence: 100,
            hasOlder: true
        ))
        #expect(r3.appliedEventCount == 40)
        #expect(r3.remainingGaps.isEmpty)
        #expect(r3.appliedContinuousCursor == 100)
        #expect(try await store.groupEventCursor(roomID: roomID) == 100)
        #expect(try await store.roomEventTailCursor(roomID: roomID) == 0)
    }

    @Test func onlyScannedRangesCloseGapsAndTheNewHeadSurvivesRestart() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "tail-\(UUID()).sqlite")
        let binding = LocalInstallationBinding(value: UUID())
        let user = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: user)
        func events(_ range: ClosedRange<UInt64>) throws -> [ClientGroupEvent] {
            try range.map { try Self.makeMessageEvent(roomID: room, senderID: user, seq: $0, text: "m\($0)") }
        }
        let first = try ClientGroupEventTailPage(roomID: room, events: events(161...240), oldestReturnedSequence: 161,
                                                 newestReturnedSequence: 240, headRoomSequence: 240, hasOlder: true)
        _ = try await store.applyGroupEventTailPage(first)
        let empty = try await store.applyGroupEventTailPage(.init(roomID: room, events: [], oldestReturnedSequence: 0,
            newestReturnedSequence: 0, headRoomSequence: 241, hasOlder: false))
        #expect(empty.remainingGaps == [.init(startSequence: 1, endSequence: 160)])
        let filtered = try await store.applyGroupEventTailPage(.init(roomID: room, events: [], oldestReturnedSequence: 81,
            newestReturnedSequence: 160, headRoomSequence: 242, hasOlder: true))
        #expect(filtered.remainingGaps == [.init(startSequence: 1, endSequence: 80)])
        #expect(try await store.applyGroupEventTailPage(first).appliedEventCount == 0)
        try await store.close()

        let reopened = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: user)
        let filled = try await reopened.applyGroupEventTailPage(.init(roomID: room, events: events(1...80), oldestReturnedSequence: 1,
            newestReturnedSequence: 80, headRoomSequence: 240, hasOlder: false))
        #expect(filled.remainingGaps.isEmpty)
        #expect(filled.appliedContinuousCursor == 240)
        #expect(filled.targetHead == 242)
        try await reopened.close()

        let recovering = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: user)
        let scope = try await recovering.beginRoomRecoveryScan(userID: user)
        let work = try await recovering.roomRecoveryWork(scope: scope, limit: 1, oldestFirst: true, now: Date())
        #expect(work.first?.targetHead == 242)
        #expect(work.first?.summaryOnly == false)
        let latest = try events(241...242)
        _ = try await recovering.applyGroupEventPage(.init(roomID: room, events: latest, nextRoomSequence: 242, hasMore: false))
        let replay = try await recovering.applyGroupEventTailPage(.init(roomID: room, events: latest,
            oldestReturnedSequence: 241, newestReturnedSequence: 242, headRoomSequence: 242, hasOlder: true))
        #expect(replay.appliedEventCount == 0)
        #expect(try await recovering.messages(in: room).map(\.roomSequence).suffix(3) == [240, 241, 242])
        try await recovering.close()
    }

    @Test func fillImmediatelyFetchesConcurrentMessagesFromTheScannedTail() async throws {
        let store = try Self.makeStore()
        let user = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        func events(_ range: ClosedRange<UInt64>) throws -> [ClientGroupEvent] {
            try range.map { try Self.makeMessageEvent(roomID: room, senderID: user, seq: $0, text: "m\($0)") }
        }
        _ = try await store.applyGroupEventTailPage(.init(roomID: room, events: events(3...3),
            oldestReturnedSequence: 3, newestReturnedSequence: 3, headRoomSequence: 3, hasOlder: true))
        let transport = try ConcurrentTailTransport(older: events(1...2), newer: events(4...5))
        let engine = GroupEventSyncEngine(transport: transport, store: store)
        let result = try await engine.synchronizeTailPage(roomID: room, beforeRoomSequence: 3)
        #expect(result?.appliedContinuousCursor == 5)
        #expect(result?.appliedEventCount == 4)
        #expect(try await store.messages(in: room).map(\.roomSequence) == [1, 2, 3, 4, 5])
        try await store.close()
    }

    @Test func cachedHistoryWaitsForTheClosestGapEvenOnAShortFirstPage() async throws {
        let store = try Self.makeStore()
        let user = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        func events(_ range: ClosedRange<UInt64>) throws -> [ClientGroupEvent] {
            try range.map { try Self.makeMessageEvent(roomID: room, senderID: user, seq: $0, text: "m\($0)", timeline: 100 + $0) }
        }
        _ = try await store.applyGroupEventPage(.init(roomID: room, events: events(1...2), nextRoomSequence: 2, hasMore: false))
        _ = try await store.applyGroupEventTailPage(.init(roomID: room, events: events(5...6),
            oldestReturnedSequence: 5, newestReturnedSequence: 6, headRoomSequence: 6, hasOlder: true))
        let latest = try await store.conversationTimelinePage(in: room, limit: 80)
        #expect(latest.messages.map(\.roomSequence) == [5, 6])
        let first = try #require(latest.messages.first)
        let before = ClientTimelineCursor(timelineSequence: first.timelineSequence, itemID: first.messageID.rawValue)
        #expect(try await store.conversationTimelinePage(in: room, before: before, limit: 80).messages.isEmpty)
        let fill = try await store.applyGroupEventPageReportingChanges(.init(roomID: room, events: events(3...4),
            nextRoomSequence: 4, hasMore: true))
        #expect(fill.appliedThrough == 6)
        #expect(try await store.conversationTimelinePage(in: room, before: before, limit: 80).messages.map(\.roomSequence) == [1, 2, 3, 4])
        _ = try await store.applyGroupEventPage(.init(roomID: room, events: [], nextRoomSequence: 7, hasMore: false))
        let checkpoint = try await store.roomReadProgress(roomID: room)
        #expect(checkpoint.applied == 7)
        #expect(checkpoint.latestMessage == 6)
        try await store.close()
    }

    @Test func partialReadCountsOnlyPeerMessagesInTheCoveredSuffix() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "unread-\(UUID()).sqlite")
        let user = UserID(uuid: UUID()), peer = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: url, installationBinding: .init(value: UUID()), userID: user)
        let scope = try await store.beginRoomRecoveryScan(userID: user)
        let scan = try await store.roomRecoveryScan(scope: scope)
        let page = try ClientUserRoomPage(rooms: [.init(roomID: room, kind: .group, viewerMembershipRevision: 1, ownerEpoch: 1)],
                                          nextCursor: nil, topologyGeneration: "topology")
        try await store.commitRoomRecoveryDirectoryPage(page, expectedCursor: nil, request: scan, now: .now)
        let item = try #require(try await store.roomRecoveryWork(scope: scope, limit: 1, oldestFirst: true, now: .now).first)
        _ = try await store.commitRoomRecoveryState(.init(roomID: room, ownerEpoch: 1, viewerMembershipRevision: 1,
            head: 4, trimmedThrough: 0, readThrough: 0, latestOwnMessageSequence: 3, unreadCount: 2), work: item, now: .now)
        let events = try (1...3).map { seq in
            try Self.makeMessageEvent(roomID: room, senderID: seq == 3 ? user : peer, seq: UInt64(seq), text: "m\(seq)")
        }
        _ = try await store.applyGroupEventPage(.init(roomID: room, events: events, nextRoomSequence: 4, hasMore: false))
        #expect(try await store.accountUnreadBadgeCount(accountID: user) == 2)
        _ = try await store.enqueueReadReceiptIntent(accountID: user, roomID: room, readThrough: 1)
        #expect(try await store.roomUnreadSnapshot(roomIDs: [room])[room]?.displayedUnread == 1)
        #expect(try await store.accountUnreadBadgeCount(accountID: user) == 1)
        _ = try await store.enqueueReadReceiptIntent(accountID: user, roomID: room, readThrough: 2)
        #expect(try await store.accountUnreadBadgeCount(accountID: user) == 0)
        try await store.close()
    }

    @Test("服务端历史裁剪下界会截断不可恢复空洞并标记历史不完整")
    func trimmedHistoryTruncatesGapAndMarksIncomplete() async throws {
        let store = try Self.makeStore()
        let roomID = try RoomID(UUID().uuidString.lowercased())
        let senderID = try UserID(UUID().uuidString.lowercased())

        let tailEvents = try (96...100).map { try Self.makeMessageEvent(roomID: roomID, senderID: senderID, seq: UInt64($0), text: "t-\($0)") }
        let result = try await store.applyGroupEventTailPage(try ClientGroupEventTailPage(
            roomID: roomID,
            events: tailEvents,
            oldestReturnedSequence: 96,
            newestReturnedSequence: 100,
            headRoomSequence: 100,
            hasOlder: false,
            logTrimmedThroughRoomSequence: 95
        ))
        #expect(result.remainingGaps.isEmpty)
        #expect(result.historyIncomplete == true)
        #expect(result.appliedContinuousCursor == 100)
    }

    @Test("正向拉取与已落盘的尾部事件重叠时幂等跳过不冲突")
    func forwardPageOverlappingTailEventsIsIdempotent() async throws {
        let store = try Self.makeStore()
        let roomID = try RoomID(UUID().uuidString.lowercased())
        let senderID = try UserID(UUID().uuidString.lowercased())

        let event1 = try Self.makeMessageEvent(roomID: roomID, senderID: senderID, seq: 1, text: "m1")
        let event2 = try Self.makeMessageEvent(roomID: roomID, senderID: senderID, seq: 2, text: "m2")
        let event3 = try Self.makeMessageEvent(roomID: roomID, senderID: senderID, seq: 3, text: "m3")

        // 先通过 Tail-First 写入 seq 3（产生空洞 [1, 2]）
        _ = try await store.applyGroupEventTailPage(try ClientGroupEventTailPage(
            roomID: roomID,
            events: [event3],
            oldestReturnedSequence: 3,
            newestReturnedSequence: 3,
            headRoomSequence: 3,
            hasOlder: true
        ))
        #expect(try await store.roomEventGaps(roomID: roomID) == [RoomEventGap(startSequence: 1, endSequence: 2)])

        // 再通过正向分页拉取 [1, 2, 3]：seq 3 应幂等跳过，不触发主键冲突，且空洞清空
        let commit = try await store.applyGroupEventPageReportingChanges(try ClientGroupEventPage(
            roomID: roomID,
            events: [event1, event2, event3],
            nextRoomSequence: 3,
            hasMore: false
        ))
        #expect(commit.insertedEventCount == 2)
        #expect(commit.appliedThrough == 3)
        #expect(try await store.roomEventGaps(roomID: roomID).isEmpty)
    }
}

private struct ConcurrentTailTransport: ClientGroupEventTransport, ClientGroupEventTailTransport {
    let older: [ClientGroupEvent]
    let newer: [ClientGroupEvent]

    func pullGroupEventTail(roomID: RoomID, beforeRoomSequence: UInt64, pageSize: Int) throws -> ClientGroupEventTailPage {
        #expect(beforeRoomSequence == 3)
        return try .init(roomID: roomID, events: older, oldestReturnedSequence: 1, newestReturnedSequence: 2,
                         headRoomSequence: 5, hasOlder: false)
    }

    func pullGroupEvents(roomID: RoomID, afterRoomSequence: UInt64, pageSize: Int) throws -> ClientGroupEventPage {
        #expect(afterRoomSequence == 3)
        #expect(pageSize == 2)
        return try .init(roomID: roomID, events: newer, nextRoomSequence: 5, hasMore: false)
    }
}
