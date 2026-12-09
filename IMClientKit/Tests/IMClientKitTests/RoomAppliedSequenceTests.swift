import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

private let appliedSequenceInstallationBinding = LocalInstallationBinding(
    value: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
)

/// "本地已应用到的房间序号"是"进入房间即已读"要推进到的位置（合同 §5.4）。
///
/// 只按最后一条可见消息上报会让房间尾部是非消息事件时未读永久停在 1，因此这里固定
/// 该访问器确实覆盖**非消息事件**。
struct RoomAppliedSequenceTests {
    @Test("an edit-only tail still advances the applied sequence")
    func editOnlyTailAdvances() async throws {
        let (store, directory) = try makeAppliedSequenceStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let room = try RoomID("00000000-0000-0000-0000-0000000004a0")

        // 编辑既不改消息行的房间序号，也不落进任何"按事件序号保存"的投影表：
        // 只有可靠房间日志的游标与事件表能证明它已经被应用。
        _ = try await store.applyGroupEventPage(try roomPage(
            room: room,
            events: [
                try .init(
                    sourceEventID: .init("00000000-0000-0000-0000-0000000004a1"),
                    roomSequence: 7,
                    projectionKind: "message",
                    payload: appliedSequenceMessagePayload(room: room, roomSequence: 7)
                ),
                try .init(
                    sourceEventID: .init("00000000-0000-0000-0000-0000000004a2"),
                    roomSequence: 8,
                    projectionKind: "message",
                    payload: appliedSequenceEditPayload(room: room, roomSequence: 8)
                )
            ],
            nextRoomSequence: 8
        ))

        #expect(try await store.roomAppliedRoomSequence(roomID: room) == 8)
        #expect(try await store.groupEventCursor(roomID: room) == 8)
    }

    @Test("a room with no local evidence has no applied sequence")
    func roomWithoutEvidenceStaysAtZero() async throws {
        let (store, directory) = try makeAppliedSequenceStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        // 零表示"本地没有任何该房间事件的证据"，界面据此不推进已读线。
        #expect(try await store.roomAppliedRoomSequence(roomID: .init("00000000-0000-0000-0000-0000000004c0")) == 0)
    }
}

private func makeAppliedSequenceStore() throws -> (GRDBLocalSyncStore, URL) {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "im-applied-sequence-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let store = try GRDBLocalSyncStore(
        databaseURL: directory.appending(path: "state.sqlite"),
        installationBinding: appliedSequenceInstallationBinding
    )
    return (store, directory)
}

private func roomPage(
    room: RoomID,
    events: [ClientGroupEvent],
    nextRoomSequence: UInt64
) throws -> ClientGroupEventPage {
    try .init(roomID: room, events: events, nextRoomSequence: nextRoomSequence, hasMore: false)
}

private func appliedSequenceMessagePayload(room: RoomID, roomSequence: UInt64) -> Data {
    appliedSequencePayload([
        "event_type": "message.accepted",
        "room_id": room.rawValue,
        "room_sequence": roomSequence,
        "message_id": String(format: "00000000-0000-0000-0000-%012llu", roomSequence),
        "message_revision": 1,
        "sender_user_id": "00000000-0000-0000-0000-0000000004ff",
        "text": "消息 \(roomSequence)",
        "server_created_at_ms": 1_750_000_000_000
    ])
}

private func appliedSequenceEditPayload(room: RoomID, roomSequence: UInt64) -> Data {
    let state: [String: Any] = [
        "event_type": "message.accepted",
        "room_id": room.rawValue,
        "room_sequence": 7,
        "timeline_sequence": 7,
        "message_id": "00000000-0000-0000-0000-000000000007",
        "message_revision": 2,
        "sender_user_id": "00000000-0000-0000-0000-0000000004ff",
        "text": "编辑后的文本",
        "media_ids": [String](),
        "media_presentations": [[String: Any]](),
        "mention_user_ids": [String](),
        "mentions_everyone": false,
        "entities": [[String: Any]](),
        "reply_to_message_id": NSNull(),
        "forwarded_from_message_id": NSNull(),
        "forwarded_from_user_id": NSNull(),
        "server_created_at_ms": 1_750_000_000_000
    ]
    return appliedSequencePayload([
        "event_type": "message.edited",
        "room_id": room.rawValue,
        "room_sequence": roomSequence,
        "message_id": "00000000-0000-0000-0000-000000000007",
        "message_revision": 2,
        "text": "编辑后的文本",
        "entities": [[String: Any]](),
        "replacement": [
            "schema_version": 1,
            "accepted_event_id": "00000000-0000-0000-0000-0000000004a1",
            "accepted_membership_revision": 0,
            "state": state
        ]
    ])
}

private func appliedSequencePayload(_ object: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: object)
}
