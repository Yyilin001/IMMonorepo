import Foundation
import IMCore
import Testing

@Suite("membership confirmation values")
struct RoomMembershipServiceTests {
    @Test("authenticated actor and immutable operation data survive encoding")
    func forwardsAuthenticatedChange() throws {
        let actor = UserID(uuid: UUID()), target = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let request = try MembershipIntent(roomID: room, actorUserID: actor, operationID: .init(uuid: UUID()),
            targetUserID: target, action: .add, expectedMembershipRevision: 4, confirmedUntilMilliseconds: 1_750_000_120_000)
        let restored = try JSONDecoder().decode(MembershipIntent.self, from: JSONEncoder().encode(request))
        #expect(restored == request)
        #expect(try restored.identity == request.identity)
        #expect(try restored.fingerprint == request.fingerprint)
    }

    @Test("self-add is rejected before the persistence boundary")
    func rejectsInvalidCommandBeforeStore() throws {
        let user = UserID(uuid: UUID())
        #expect(throws: MembershipOperationValidationError.invalidIntent) {
            try MembershipIntent(roomID: .init(uuid: UUID()), actorUserID: user, operationID: .init(uuid: UUID()),
                targetUserID: user, action: .add, expectedMembershipRevision: 1, confirmedUntilMilliseconds: 1_750_000_120_000)
        }
    }

    @Test("self-remove remains a valid immutable exit intent")
    func acceptsSelfExitIntent() throws {
        let user = UserID(uuid: UUID())
        let intent = try MembershipIntent(roomID: .init(uuid: UUID()), actorUserID: user,
            operationID: .init(uuid: UUID()), targetUserID: user, action: .remove,
            expectedMembershipRevision: 1, confirmedUntilMilliseconds: 1_750_000_120_000)
        #expect(intent.actorUserID == intent.targetUserID)
        #expect(intent.action == .remove)
        #expect(try JSONDecoder().decode(MembershipIntent.self, from: JSONEncoder().encode(intent)) == intent)
    }
}
