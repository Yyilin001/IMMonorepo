@testable import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("Room transaction outcome and granted authority")
struct RoomTransactionAttemptTests {
    private enum Failure: Error, Equatable { case body, transport }

    @Test("only a successfully returned body can have dispatched COMMIT")
    func bodyFailure() async throws {
        let attempt = RoomTransactionAttempt()
        do {
            let _: Int = try await attempt.body { throw Failure.body }
            Issue.record("body should fail")
        } catch {
            #expect(attempt.classify(error) as? Failure == .body)
        }
        let neverEntered = RoomTransactionAttempt()
        #expect(neverEntered.classify(Failure.transport) as? Failure == .transport)
    }

    @Test("lost COMMIT response and cancellation after body success remain unknown")
    func commitFailure() async throws {
        let attempt = RoomTransactionAttempt()
        let result = try await attempt.body { 7 }
        #expect(result == 7)
        #expect(attempt.classify(Failure.transport) is RoomTransactionOutcomeUnknown)
        #expect(attempt.classify(CancellationError()) is RoomTransactionOutcomeUnknown)
        // A subsequent retry owns a fresh journal; a prior successful body
        // cannot turn its early pool/admission failure into an unknown write.
        #expect(RoomTransactionAttempt().classify(Failure.body) as? Failure == .body)
    }

    @Test("scope rejects duplicate epochs, ungranted rooms and cross-shard batches")
    func scopeAuthority() throws {
        let token = try makeToken()
        let scope = try RoomActivationWriteScope(tokens: [token])
        #expect(try scope.token(for: token.roomID.uuidValue!) == token)
        #expect(throws: RoomActorStateError.activationChanged) {
            try scope.token(for: UUID())
        }
        #expect(throws: RoomActorStateError.activationChanged) {
            try RoomActivationWriteScope(tokens: [token, token])
        }
        let other = try makeToken(shard: "other")
        #expect(throws: RoomActorStateError.activationChanged) {
            try RoomActivationWriteScope(tokens: [token, other])
        }
        #expect(throws: RoomActorStateError.activationChanged) {
            try RoomActivationWriteScope(tokens: [])
        }
    }

    private func makeToken(shard: String = "owner") throws -> RoomActivationToken {
        .init(roomID: .init(uuid: UUID()), owner: try .init(shardID: shard, epoch: 0),
              activationEpoch: try .init(1),
              host: .init(hostID: try .init("host"), incarnationID: UUID()))
    }
}
