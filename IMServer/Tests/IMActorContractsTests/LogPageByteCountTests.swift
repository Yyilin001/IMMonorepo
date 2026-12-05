@testable import IMActorContracts
import Foundation
import IMCore
import Testing

struct LogPageByteCountTests {
    @Test(arguments: [0, 1, 127, 128, 16383, 16384])
    func matchesGeneratedEncoding(payloadBytes: Int) throws {
        let entry = try ActorRoomLogEntryWire(sourceEventID: .init(uuid: UUID()),
            roomSequence: UInt64(Int64.max), projectionKind: "消息📨", payload: Data(repeating: 255, count: payloadBytes))
        for count in [0, 1, 2] {
            let page = try ActorRoomLogPageWire(roomID: .init(uuid: UUID()), events: Array(repeating: entry, count: count),
                nextRoomSequence: UInt64(Int64.max), hasMore: count > 0, logTrimmedThroughRoomSequence: 0)
            #expect(try page.protobufResponseByteCount() == ActorProtobuf.encode(RoomResponse.roomLog(.page(page))).count)
        }
    }
}
