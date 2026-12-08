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

    private static func makeMessageEvent(roomID: RoomID, senderID: UserID, seq: UInt64, text: String) throws -> ClientGroupEvent {
        let messageID = UUID().uuidString.lowercased()
        let eventID = try EventID(UUID().uuidString.lowercased())
        let json: [String: Any] = [
            "event_type": "message.accepted",
            "message_id": messageID,
            "room_id": roomID.rawValue,
            "room_sequence": seq,
            "timeline_sequence": seq,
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
        let payload = try JSONSerialization.data(withJSONObject: json)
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
