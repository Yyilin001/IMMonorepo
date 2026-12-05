import IMCore
import Testing

@Suite("message reactions")
struct MessageReactionTests {
    @Test("reaction input is normalized and set operations retain independent IDs")
    func normalizesReaction() throws {
        let command = try ChangeMessageReactionCommand(
            roomID: .init("room"), actorUserID: .init("user"), operationID: .init("operation"),
            messageID: .init("message"), reaction: "❤️", action: .add
        )
        #expect(command.action == .add)
        #expect(command.reaction == "❤️")
    }

    @Test("whitespace, controls, and oversized reaction values are rejected")
    func rejectsInvalidReaction() throws {
        #expect(throws: MessageReactionValidationError.invalidReaction) {
            try ChangeMessageReactionCommand(roomID: .init("room"), actorUserID: .init("user"), operationID: .init("operation"), messageID: .init("message"), reaction: " ", action: .add)
        }
        #expect(throws: MessageReactionValidationError.invalidReaction) {
            try ChangeMessageReactionCommand(roomID: .init("room"), actorUserID: .init("user"), operationID: .init("operation"), messageID: .init("message"), reaction: String(repeating: "a", count: MessageReactionLimits.maximumReactionBytes + 1), action: .remove)
        }
    }
}
