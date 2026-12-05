@testable import IMServerApplication
@testable import IMServerContracts
import IMCore
@testable import IMServerInfrastructure
import Testing

struct GroupSubscriptionBoundsTests {
    @Test(arguments: ["watermark", "membership"], [UInt64(0), 1, UInt64(Int64.max), UInt64(Int64.max) + 1, UInt64.max])
    func returnedBounds(field: String, value: UInt64) async throws {
        let room = try RoomID("room"), user = try UserID("user")
        func construct() throws -> GroupEventSubscription {
        return try GroupEventSubscription(roomID: room,
            highWatermark: field == "watermark" ? value : 1,
            membershipRevision: field == "membership" ? value : 1)
        }
        if value > UInt64(Int64.max) {
            #expect(throws: GroupEventLogError.corruptPersistenceState) { try construct() }
            return
        }
        let expected = try construct()
        let service = GroupEventLogService(store: SubscriptionBoundsStore(value: expected))
        #expect(try await service.subscribe(roomID: room, actorUserID: user) == expected)
    }
}

private struct SubscriptionBoundsStore: GroupEventLogStore {
    let value: GroupEventSubscription
    func subscribe(roomID: RoomID, actorUserID: UserID) async throws -> GroupEventSubscription { value }
    func pull(roomID: RoomID, actorUserID: UserID, afterRoomSequence: UInt64, pageSize: Int) async throws -> GroupEventLogPage {
        throw GroupEventLogError.invalidRequest
    }
}
