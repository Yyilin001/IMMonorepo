import Foundation
import IMServerContracts
import Testing

struct RoomDispatchPositionTests {
    @Test func cursorTiesCompareUUIDBytesBeforeLaterRoomSequences() throws {
        let eventIDs = try [
            "00000000-0000-0000-0000-0000000000ff",
            "00000000-0000-0000-0000-000000000100",
            "00000000-0000-0000-00ff-000000000000",
            "ff000000-0000-0000-0000-000000000000",
        ].map { try #require(UUID(uuidString: $0)) }
        let expected = eventIDs.map { RoomDispatchPosition(sequence: 42, eventID: $0) }
        let later = RoomDispatchPosition(sequence: 43, eventID: eventIDs[0])
        #expect(([later] + Array(expected.reversed())).sorted() == expected + [later])
        #expect(!(expected[0] < expected[0]))
    }
}
