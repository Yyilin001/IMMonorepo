import Foundation
import Testing
@testable import IMCore

@Suite("Frozen message mutations") struct MessageMutationOperationTests {
    @Test func bindingAndValidatedDecoding() throws {
        let room=RoomID(uuid:UUID()),actor=UserID(uuid:UUID()),message=MessageID(uuid:UUID()),operation=MessageEditOperationID(uuid:UUID())
        let domain=try EditMessageCommand(roomID:room,actorUserID:actor,operationID:operation,messageID:message,expectedMessageRevision:1,text:"Exact é",maximumUTF8Bytes:64)
        let a=try MessageEditOperationCommand(command:domain,firstSubmissionDeadlineMilliseconds:1000)
        let b=try MessageEditOperationCommand(command:domain,firstSubmissionDeadlineMilliseconds:1001)
        #expect(try a.identity==b.identity && a.fingerprint != b.fingerprint)
        #expect(try JSONDecoder().decode(MessageEditOperationCommand.self,from:JSONEncoder().encode(a))==a)
        #expect(throws:MessageOperationValidationError.invalidDeadline) { try MessageEditOperationCommand(command:domain,firstSubmissionDeadlineMilliseconds:0) }
        let commit=try MessageMutationCommit(messageID:message,messageRevision:2,roomSequence:3,eventID:.init(uuid:UUID()))
        let receipt=try MessageMutationReceipt(identity:a.identity,fingerprint:a.fingerprint,outcome:.committed(commit),resolvedAtMilliseconds:1000)
        #expect(try JSONDecoder().decode(MessageMutationReceipt.self,from:JSONEncoder().encode(receipt))==receipt)
        #expect(try !receipt.validates(identity:b.identity,fingerprint:b.fingerprint))
        #expect(throws:MessageOperationValidationError.invalidReceipt) { try MessageMutationCommit(messageID:message,messageRevision:0,roomSequence:3,eventID:.init(uuid:UUID())) }
    }
}

@Suite("Frozen sends preserve domain fingerprint") struct MessageSendOperationTests {
    @Test func executionEnvelopeBinding() throws {
        let domain=try SendMessageCommand(roomID:.init(uuid:UUID()),senderUserID:.init(uuid:UUID()),clientMessageID:.init(uuid:UUID()),text:"Original",limits:.init(maxUTF8Bytes:64))
        let a=try MessageSendOperationCommand(command:domain,firstSubmissionDeadlineMilliseconds:1000)
        let b=try MessageSendOperationCommand(command:domain,firstSubmissionDeadlineMilliseconds:1001)
        #expect(a.command.fingerprint==b.command.fingerprint && domain.fingerprint.version==3)
        #expect(try a.fingerprint.version==1 && a.fingerprint != b.fingerprint)
        #expect(try JSONDecoder().decode(MessageSendOperationCommand.self,from:JSONEncoder().encode(a))==a)
        let hint=try MessageOperationRetryHint(identity:a.identity,fingerprint:a.fingerprint,reason:.rateLimited,retryAfterMilliseconds:2000)
        #expect(try JSONDecoder().decode(MessageOperationRetryHint.self,from:JSONEncoder().encode(hint))==hint)
        #expect(throws:MessageOperationValidationError.invalidReceipt) { try MessageOperationRetryHint(identity:a.identity,fingerprint:a.fingerprint,reason:.rateLimited,retryAfterMilliseconds:0) }
        let acceptance=try MessageOperationAcceptance(messageID:.init(uuid:UUID()),roomSequence:1)
        let receipt=try MessageSendOperationReceipt(identity:a.identity,fingerprint:a.fingerprint,outcome:.accepted(acceptance),resolvedAtMilliseconds:1000)
        #expect(try JSONDecoder().decode(MessageSendOperationReceipt.self,from:JSONEncoder().encode(receipt))==receipt)
        #expect(try !receipt.validates(identity:b.identity,fingerprint:b.fingerprint))
    }
}
