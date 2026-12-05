import IMServerApplication
import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
import IMServerInfrastructure
import Testing

@Suite("Room log wire preserves durable recovery facts")
struct ActorRoomLogWireTests {
    @Test("full page round trip preserves event bytes, identity and trimmed floor")
    func pageRoundTrip() throws {
        let page = try GroupEventLogPage(
            roomID: RoomID("room"),
            events: [
                .init(
                    sourceEventID: EventID("event"), roomSequence: 43,
                    projectionKind: "message.edited",
                    payload: Data([0, 255, 1, 127])
                ),
            ],
            nextRoomSequence: 43, hasMore: true, logTrimmedThroughRoomSequence: 42
        )
        let wire = try ActorRoomLogPageWire(page)
        let decoded = try JSONDecoder().decode(
            ActorRoomLogPageWire.self, from: JSONEncoder().encode(wire)
        )
        #expect(try decoded.domainValue() == page)
    }

    @Test("subscription keeps its membership revision independent of the head")
    func subscriptionRoundTrip() throws {
        let subscription = try GroupEventSubscription(
            roomID: RoomID("room"), highWatermark: 125, membershipRevision: 7
        )
        let result = try RoomLogQueryResult.subscription(.init(subscription))
        let decoded = try JSONDecoder().decode(
            RoomLogQueryResult.self, from: JSONEncoder().encode(result)
        )
        guard case .subscription(let wire) = decoded else {
            Issue.record("wire result kind changed")
            return
        }
        #expect(try wire.domainValue() == subscription)
    }

    @Test("untrusted cursors and page sizes are rejected during decoding")
    func badRequest() throws {
        let request = try ActorRoomLogPullWire(
            roomID: RoomID("room"), actorUserID: UserID("actor"),
            afterRoomSequence: 0, pageSize: 500
        )
        #expect(ActorRoomLogPullWire.maximumPageSize == GroupEventLogService.maximumPageSize)
        let value = RoomLogQuery.pull(request)
        #expect(try JSONDecoder().decode(
            RoomLogQuery.self, from: JSONEncoder().encode(value)
        ) == value)
        var object = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(request)
        ) as? [String: Any])
        object["pageSize"] = 501
        #expect(throws: ActorRoomLogWireError.invalidPageSize) {
            try JSONDecoder().decode(
                ActorRoomLogPullWire.self, from: JSONSerialization.data(withJSONObject: object)
            )
        }
        object["pageSize"] = 1
        object["afterRoomSequence"] = UInt64.max
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(
                ActorRoomLogPullWire.self, from: JSONSerialization.data(withJSONObject: object)
            )
        }
    }

    @Test("malformed output cannot introduce a zero event or overflowed revision")
    func badResponse() throws {
        let entry = try ActorRoomLogEntryWire(
            sourceEventID: EventID("event"), roomSequence: 1,
            projectionKind: "message.accepted", payload: Data()
        )
        var object = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(entry)
        ) as? [String: Any])
        object["roomSequence"] = 0
        #expect(throws: ActorRoomLogWireError.invalidSequence) {
            try JSONDecoder().decode(
                ActorRoomLogEntryWire.self, from: JSONSerialization.data(withJSONObject: object)
            )
        }
        #expect(throws: (any Error).self) {
            try ActorRoomLogSubscriptionWire(
                roomID: RoomID("room"), highWatermark: 1, membershipRevision: UInt64.max
            )
        }
    }
}
