import IMServerContracts
import IMActorContracts
import IMCore

public struct RoomMediaAuthorizationDomainExecutor: Sendable {
    private let token: RoomActivationToken
    private let store: any RoomMediaAuthorizationStoring

    package init(token: RoomActivationToken, store: any RoomMediaAuthorizationStoring) {
        self.token = token
        self.store = store
    }

    public func execute(_ query: RoomMediaAuthorizationQuery) async throws -> RoomMediaAuthorizationResult {
        guard query.roomID == token.roomID else {
            throw RoomActorStateError.activationChanged
        }
        return try await store.execute(query)
    }

    package func executeProfileVisibilityBatch(_ requests: [ActorProfileVisibilityBatchWire]) async throws -> [RoomMediaAuthorizationResult] {
        guard !requests.isEmpty, requests.allSatisfy({ $0.roomID == token.roomID }) else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        return try await store.executeProfileVisibilityBatch(requests)
    }
}
