import Foundation
import IMActorContracts
import IMCore
import Testing

@Suite("actor invitation wire contract")
struct ActorInvitationWireContractTests {
    @Test func secretNeverAppearsInDescriptionAndBaselineKeepsActor() throws {
        let secret = ActorInviteSecretWire(rawValue: String(repeating: "x", count: 43))
        #expect(!secret.description.contains(secret.rawValue))
        let room = RoomID(uuid: UUID()), actor = UserID(uuid: UUID())
        let query = GroupInvitationOperationBaselineQuery(roomID: room, actorUserID: actor)
        let decoded = try JSONDecoder().decode(GroupInvitationOperationBaselineQuery.self, from: JSONEncoder().encode(query))
        #expect(decoded == query)
        #expect(secret.debugDescription == secret.description)
    }
}
