import Foundation
import IMCore
import Testing

struct PersonalPreferenceOperationTests {
    @Test func fingerprintFreezesRevisionAndDeadline() throws {
        let actor = try UserID("actor")
        let room = try RoomID("room")
        let operation = try ConversationPreferenceOperationID("operation")
        let a = try ConversationStateCommand(
            operationID: operation, roomID: room, isPinned: true, isArchived: false, muteUntil: nil,
            expectedRevision: .initial, firstSubmissionDeadlineMilliseconds: 1000)
        let b = try ConversationStateCommand(
            operationID: operation, roomID: room, isPinned: true, isArchived: false, muteUntil: nil,
            expectedRevision: .init(rawValue: 1)!, firstSubmissionDeadlineMilliseconds: 1000)
        #expect(try a.identity(actorUserID: actor) == b.identity(actorUserID: actor))
        #expect(try a.fingerprint(actorUserID: actor) != b.fingerprint(actorUserID: actor))
        let decoded = try JSONDecoder().decode(ConversationStateCommand.self, from: JSONEncoder().encode(a))
        #expect(decoded == a)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(PersonalPreferenceRevision.self, from: Data("18446744073709551615".utf8))
        }
        let wrong = try OperationIdentity(
            accountID: actor, scope: .account(actor), operation: .profileUpdate(.init("profile")))
        #expect(throws: PersonalPreferenceOperationError.invalidScope) {
            try PersonalPreferenceRecoveryRequest(
                identity: wrong, fingerprint: a.fingerprint(actorUserID: actor), action: .query)
        }
    }
    @Test func receiptValidatesCommittedEntity() throws {
        let actor = try UserID("actor")
        let room = try RoomID("room")
        let other = try RoomID("other")
        let command = try ConversationStateCommand(
            operationID: .init("operation"), roomID: room, isPinned: true, isArchived: false, muteUntil: nil,
            expectedRevision: .initial, firstSubmissionDeadlineMilliseconds: 1000)
        let value = ConversationState(
            roomID: other, isPinned: true, isArchived: false, muteUntil: nil, updatedAt: Date(),
            revision: .init(rawValue: 1)!)
        #expect(throws: PersonalPreferenceOperationError.invalidReceipt) {
            try PersonalPreferenceReceipt(
                identity: command.identity(actorUserID: actor), fingerprint: command.fingerprint(actorUserID: actor),
                outcome: .committed(.conversationState(value)), resolvedAtMilliseconds: 1)
        }
    }
}
