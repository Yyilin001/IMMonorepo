import IMServerContracts
import IMActorCluster
import IMActorContracts
import IMActorRuntime
import IMServerApplication

/// Startup binds the host's actual reservation coordinator once. Inbound RPCs
/// cannot execute before that boundary exists or after it has been closed.
package actor RoomForwardPairService: RoomForwardPairServing {
    private let shardID: String
    private let executor: ActorForwardPairDomainExecutor
    private var coordinator: RoomReservationCoordinator?
    private var closed = false

    package init(shardID: String, executor: ActorForwardPairDomainExecutor) {
        self.shardID = shardID
        self.executor = executor
    }

    package func bind(_ coordinator: RoomReservationCoordinator) throws {
        guard !closed else { throw PolicyAuthorizationLifecycleError.closed }
        guard self.coordinator == nil else { throw PolicyAuthorizationLifecycleError.identityConflict }
        self.coordinator = coordinator
    }

    package func close() {
        closed = true
        // The coordinator's directory retains a local client capability back
        // to this inbound service. Break that cycle after ingress drains.
        // An already executing call retains its own coordinator until SQL ends.
        coordinator = nil
    }

    package func forwardPair(_ pair: ActorForwardPairWire, token: RoomActivationToken,
        deadline: ContinuousClock.Instant) async throws -> ActorForwardMessageResultWire {
        guard !closed else { throw RoomCallFailure.notAccepted(.retired) }
        guard let coordinator else { throw RoomCallFailure.notAccepted(.unavailable) }
        guard token.roomID == pair.targetRoomID, token.owner.shardID == shardID else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        return try await coordinator.withReservations(source: pair.source.roomID,
            target: pair.targetRoomID, deadline: deadline) { [executor, shardID] grants in
            if grants.first(where: { $0.token.roomID == pair.targetRoomID })?.token != token {
                return .rolledBack(.staleActivation)
            }
            guard grants.allSatisfy({ $0.token.owner.shardID == shardID }) else { return .rolledBack(.unavailable) }
            do {
                return .committed(try await executor.execute(pair,
                    activationTokens: grants.map(\.token), deadline: deadline))
            } catch {
                // 已知的房间对业务拒绝是彼此独立的结果；
                // 无关目标仍可完成它自己的房间对操作。
                if let code = actorForwardPairBusinessFailure(error) {
                    return .committed(.init(sourceMessageID: pair.source.messageID,
                        targetRoomID: pair.targetRoomID, messageID: nil,
                        roomSequence: nil, errorCode: code))
                }
                return roomDomainCompletion(error)
            }
        }
    }
}

private func actorForwardPairBusinessFailure(_ error: any Error) -> String? {
    switch error {
    case RoomWriteStoreError.actorNotEligible: "FORBIDDEN"
    case RoomWriteStoreError.roomNotFound: "NOT_FOUND"
    case RoomWriteStoreError.actorMuted: "ACTOR_MUTED"
    case RoomWriteStoreError.roomFrozen: "ROOM_FROZEN"
    case RoomWriteStoreError.strangerMessageLimitReached: "RATE_LIMITED"
    case MediaStoreError.mediaUnavailable, MediaStoreError.mediaExpired,
         MediaStoreError.invalidStateTransition: "MEDIA_UNAVAILABLE"
    default: nil
    }
}
