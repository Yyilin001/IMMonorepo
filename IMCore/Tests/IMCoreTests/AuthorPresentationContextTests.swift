import Foundation
import IMCore
import Testing

struct AuthorPresentationContextTests {
    @Test func independentStartDoesNotRequireARoom() throws {
        let stream = UUID(), view = UUID(), room = RoomID(uuid: UUID())
        #expect(try AuthorPresentationStart(streamID: stream, viewID: view, messageRoomIDs: []).messageRoomIDs.isEmpty)
        #expect(try AuthorPresentationStart(streamID: stream, viewID: view, messageRoomIDs: [room]).messageRoomIDs == [room])
        for rooms in [[room, room], (0..<9).map { _ in RoomID(uuid: UUID()) }, [try RoomID("not-a-uuid")]] {
            #expect(throws: ResourceValidationError.self) {
                try AuthorPresentationStart(streamID: stream, viewID: view, messageRoomIDs: rooms)
            }
        }
    }

    @Test func fullKeysAreDistinctForInterestAndReceipt() throws {
        let stream = UUID(), view = UUID(), user = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let keys: [ProfileViewLookupKey] = [.init(userID: user, context: .room(room)),
            .init(userID: user, context: .groupJoinReview(room)), .init(userID: user, context: .relationship),
            .init(userID: user, context: .directConversation)]
        #expect(try AuthorPresentationInterests(streamID: stream, viewID: view, sequence: 1, keys: keys).keys == keys)
        #expect(try AuthorPresentationReceipt(streamID: stream, viewID: view, sequence: 1, keys: keys,
            minimumRemainingMilliseconds: 0).keys == keys)
        for invalid in [keys + [keys[0]], [.init(userID: user, context: .room(try RoomID("not-a-uuid")))]] {
            #expect(throws: ResourceValidationError.self) {
                try AuthorPresentationInterests(streamID: stream, viewID: view, sequence: 1, keys: invalid)
            }
            #expect(throws: ResourceValidationError.self) {
                try AuthorPresentationReceipt(streamID: stream, viewID: view, sequence: 1, keys: invalid, minimumRemainingMilliseconds: 0)
            }
        }
    }
}
