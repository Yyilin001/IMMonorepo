@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("message reaction service")
struct MessageReactionServiceTests {
    @Test("authenticated reaction intent reaches the store with durable event and plan IDs")
    func forwardsReaction() async throws {
        let store = ReactionStoreSpy()
        let service = MessageReactionService(store: store, capacityProfile: try profile(), now: { Date(timeIntervalSince1970: 1_750_000_000) })
        let request = AuthenticatedMessageReaction(roomID: try .init("00000000-0000-0000-0000-000000000901"), actorUserID: try .init("00000000-0000-0000-0000-000000000902"), operationID: try .init("00000000-0000-0000-0000-000000000903"), messageID: try .init("00000000-0000-0000-0000-000000000904"), reaction: "👍", action: .add)

        let result = try await service.change(request)

        guard case .changed(let change) = result else { Issue.record("expected reaction change"); return }
        #expect(await store.command()?.actorUserID == request.actorUserID)
        #expect(change.reaction == "👍")
        #expect(UUID(uuidString: change.eventID.rawValue) != nil)
    }

    private func profile() throws -> CapacityProfile {
        try .init(id: "standard", limits: .init(maxEligibleMembers: 10, maxCommandsPerWindow: 10,    retryAfterSeconds: 1))
    }
}

private actor ReactionStoreSpy: MessageReactionStore {
    private var captured: ChangeMessageReactionCommand?
    func change(command: ChangeMessageReactionCommand, capacityProfile _: CapacityProfile, eventID: EventID, now: Date) throws -> MessageReactionOutcome {
        captured = command
        return .changed(try .init(roomID: command.roomID, messageID: command.messageID, actorUserID: command.actorUserID, reaction: command.reaction, action: command.action, roomSequence: 1, eventID: eventID, createdAt: now))
    }
    func command() -> ChangeMessageReactionCommand? { captured }
}
