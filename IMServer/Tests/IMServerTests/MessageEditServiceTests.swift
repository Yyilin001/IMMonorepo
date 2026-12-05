@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("message edit service")
struct MessageEditServiceTests {
    @Test("authenticated edit intent forwards its revision fence and durable IDs")
    func forwardsEdit() async throws {
        let store = EditStoreSpy()
        let service = MessageEditService(store: store, capacityProfile: try profile(), maximumTextUTF8Bytes: 64, now: { Date(timeIntervalSince1970: 1_750_000_000) })
        let request = AuthenticatedMessageEdit(roomID: try .init("00000000-0000-0000-0000-000000000911"), actorUserID: try .init("00000000-0000-0000-0000-000000000912"), operationID: try .init("00000000-0000-0000-0000-000000000913"), messageID: try .init("00000000-0000-0000-0000-000000000914"), expectedMessageRevision: 4, text: "replacement")

        let result = try await service.edit(request)

        guard case .edited(let edit) = result else { Issue.record("expected edit"); return }
        #expect(await store.command()?.expectedMessageRevision == 4)
        #expect(edit.text == "replacement")
        #expect(UUID(uuidString: edit.eventID.rawValue) != nil)
    }

    private func profile() throws -> CapacityProfile {
        try .init(id: "standard", limits: .init(maxEligibleMembers: 10, maxCommandsPerWindow: 10,    retryAfterSeconds: 1))
    }
}

private actor EditStoreSpy: MessageEditStore {
    private var captured: EditMessageCommand?
    func edit(command: EditMessageCommand, capacityProfile _: CapacityProfile, eventID: EventID, now: Date) throws -> MessageEditOutcome {
        captured = command
        return .edited(try .init(roomID: command.roomID, messageID: command.messageID, text: command.text, messageRevision: command.expectedMessageRevision + 1, roomSequence: 2, eventID: eventID, createdAt: now))
    }
    func command() -> EditMessageCommand? { captured }
}
