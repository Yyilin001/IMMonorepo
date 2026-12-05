import Foundation
import IMActorContracts
import IMCore
import Testing

@Suite("D1 messaging wire contract")
struct ActorMessagingContractTests {
    @Test("typed operation commands preserve scope, frozen deadline and replay identity")
    func commands() throws {
        let room = RoomID(uuid: UUID()), user = UserID(uuid: UUID()), message = MessageID(uuid: UUID())
        let send = try MessageSendOperationCommand(command: .init(roomID: room, senderUserID: user,
            clientMessageID: .init(uuid: UUID()), text: "hello", limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
        let commands: [RoomMessagingCommand] = [
            .sendOperation(send),
            .editOperation(try .init(command: .init(roomID: room, actorUserID: user, operationID: .init(uuid: UUID()),
                messageID: message, expectedMessageRevision: 2, text: "edited", maximumUTF8Bytes: 64), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)),
            .withdrawOperation(try .init(command: .init(roomID: room, actorUserID: user, operationID: .init(uuid: UUID()),
                messageID: message, expectedMessageRevision: 3), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)),
        ]
        for command in commands {
            #expect(command.roomID == room && command.actorUserID == user)
            #expect(command.retryPolicy == .durableIdempotent)
            let decoded = try JSONDecoder().decode(RoomMessagingCommand.self, from: JSONEncoder().encode(command))
            #expect(decoded == command && decoded.operationID == command.operationID)
        }
        #expect(commands[0].operationID == .send(send.command.clientMessageID))
    }

    @Test("current result families preserve unresolved and fingerprint conflict distinctly")
    func results() throws {
        let results: [RoomMessagingResult] = [
            .sendOperation(.unresolved), .sendOperation(.fingerprintConflict),
            .mutation(.unresolved), .mutation(.fingerprintConflict),
        ]
        for result in results {
            #expect(try JSONDecoder().decode(RoomMessagingResult.self, from: JSONEncoder().encode(result)) == result)
        }
    }
}
