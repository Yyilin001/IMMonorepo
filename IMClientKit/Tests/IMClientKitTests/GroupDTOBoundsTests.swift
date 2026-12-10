import Foundation
import IMCore
import IMClientKit
import Testing

struct GroupDTOBoundsTests {
    @Test(arguments: [Int.min, -1, 0, 1, Int.max])
    func commitCount(value: Int) throws {
        if value < 0 {
            #expect(throws: ClientSyncError.invalidRecordOrdering) {
                try GroupEventPageCommit(appliedThrough: 0, insertedEventCount: value)
            }
        } else {
            #expect(try GroupEventPageCommit(appliedThrough: 0, insertedEventCount: value).insertedEventCount == value)
        }
    }

    @Test(arguments: ["event", "page", "subscription", "members", "commit"], [UInt64(0), 1, UInt64(Int64.max), UInt64(Int64.max) + 1, UInt64.max])
    func construction(field: String, value: UInt64) throws {
        let room = RoomID(uuid: UUID())
        func construct() throws -> UInt64 {
            switch field {
            case "event": return try ClientGroupEvent(sourceEventID: .init(uuid: UUID()), roomSequence: value, projectionKind: "message", payload: testRoomEventPayloadData(["event_type": "message.accepted", "room_id": room.rawValue, "message_id": UUID().uuidString, "room_sequence": 1, "sender_user_id": UUID().uuidString, "text": "ok", "server_created_at_ms": 1000])).roomSequence
            case "page": return try ClientGroupEventPage(roomID: room, events: [], nextRoomSequence: value, hasMore: false).nextRoomSequence
            case "members": return try ClientRoomMembersPage(roomID: room, membershipRevision: value, actorRole: .member, members: [], nextCursor: nil).membershipRevision
            case "commit": return try GroupEventPageCommit(appliedThrough: value, insertedEventCount: 0).appliedThrough
            default: return try ClientGroupEventSubscription(roomID: room, highWatermark: value).highWatermark
            }
        }
        if value > UInt64(Int64.max) {
            #expect(throws: ClientSyncError.storageRangeExceeded) { try construct() }
        } else if value == 0 && field == "event" {
            #expect(throws: ClientSyncError.invalidRecordOrdering) { try construct() }
        } else { #expect(try construct() == value) }
    }
}
