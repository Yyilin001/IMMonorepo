@testable import IMV2ServerGateway
@testable import IMV2ServerApplication
@testable import IMV2ServerContracts
import Foundation
import IMV2ActorContracts
import IMV2Core
@testable import IMV2Server
@testable import IMV2ServerInfrastructure
import Testing

@Suite("Gateway RoomRef composition")
struct V2GatewayRoomActorCompositionTests {
    @Test("event log pull and subscription use only the room capability")
    func eventLogBoundary() async throws {
        let room = RoomID(uuid: UUID()), user = UserID(uuid: UUID())
        let calls = GatewayRoomCalls()
        let page = try V2GroupEventLogPage(roomID: room, events: [],
            nextRoomSequence: 7, hasMore: false)
        let subscription = try V2GroupEventSubscription(roomID: room,
            highWatermark: 7, membershipRevision: 4)
        let caller = V2RoomRefUserCaller(timeout: .seconds(5)) { request, principal, deadline in
            #expect(principal == user && deadline > .now)
            switch request {
            case .roomLog(.pull(let query)):
                #expect(query.roomID == room && query.afterRoomSequence == 7)
                await calls.add("pull")
                return .roomLog(.page(try .init(page)))
            case .roomLog(.subscribe(let query)):
                #expect(query.roomID == room)
                await calls.add("subscribe")
                return .roomLog(.subscription(try .init(subscription)))
            default:
                Issue.record("event log escaped its room capability")
                throw V2RoomCallFailure.outcomeUnknown
            }
        }
        let client = V2RoomRefGroupEventLogClient(rooms: .init(caller: caller))
        #expect(try await client.pull(roomID: room, actorUserID: user,
            afterRoomSequence: 7, pageSize: 10) == page)
        #expect(try await client.subscribe(roomID: room, actorUserID: user) == subscription)
        #expect(await calls.values() == ["pull", "subscribe"])
    }
}

private actor GatewayRoomCalls {
    private var recorded: [String] = []
    func add(_ value: String) { recorded.append(value) }
    func values() -> [String] { recorded }
}
