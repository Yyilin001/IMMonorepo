@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMActorContracts
import Testing

struct ActorMessagingErrorWireTests {
    @Test("closed domain errors survive the response and facade boundary")
    func roundTrip() throws {
        let errors: [ActorMessagingErrorWire] =
            ActorMessagingSendStoreErrorWire.allCases.map { .sendStore($0) }
            + ActorMessagingEditStoreErrorWire.allCases.map { .editStore($0) }
            + ActorMessagingWithdrawalStoreErrorWire.allCases.map { .withdrawalStore($0) }
            + ActorMessagingReactionStoreErrorWire.allCases.map { .reactionStore($0) }
            + ActorMessagingSendValidationErrorWire.allCases.map { .sendValidation($0) }
            + ActorMessagingEditValidationErrorWire.allCases.map { .editValidation($0) }
            + ActorMessagingReactionValidationErrorWire.allCases.map { .reactionValidation($0) }
            + ActorMessagingRevisionErrorWire.allCases.map { .revision($0) }
            + ActorMessagingContentErrorWire.allCases.map { .content($0) }
            + ActorMessagingMentionErrorWire.allCases.map { .mention($0) }
            + ActorMessagingMediaErrorWire.allCases.map { .media($0) }
            + ActorMessagingCoreErrorWire.allCases.map { .core($0) }
            + ActorMessagingMappingErrorWire.allCases.map { .mapping($0) }
        for failure in errors {
            let response = RoomResponse.messaging(.failure(failure))
            #expect(try JSONDecoder().decode(RoomResponse.self,
                from: JSONEncoder().encode(response)) == response)
            #expect(ActorMessagingErrorWire(domainError: failure.domainError()) == failure)
        }
    }

    @Test("unknown COMMIT, lease failures and cancellation never become domain results")
    func infrastructureIsNotDomain() {
        #expect(ActorMessagingErrorWire(domainError: RoomTransactionOutcomeUnknown()) == nil)
        #expect(ActorMessagingErrorWire(domainError: RoomActorStateError.activationChanged) == nil)
        #expect(ActorMessagingErrorWire(domainError: RoomCallFailure.outcomeUnknown) == nil)
        #expect(ActorMessagingErrorWire(domainError: CancellationError()) == nil)
    }
}
