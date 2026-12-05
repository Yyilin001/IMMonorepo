import IMV2ServerContracts
import IMV2ActorCluster
import IMV2ActorContracts
import IMV2ActorRuntime
import IMV2ServerApplication

/// Startup binds the host's actual reservation coordinator once. Inbound RPCs
/// cannot execute before that boundary exists or after it has been closed.
package actor V2RoomForwardPairService: V2RoomForwardPairServing {
    private let shardID: String
    private let executor: V2ActorForwardPairDomainExecutor
    private var coordinator: V2RoomReservationCoordinator?
    private var closed = false

    package init(shardID: String, executor: V2ActorForwardPairDomainExecutor) {
        self.shardID = shardID
        self.executor = executor
    }

    package func bind(_ coordinator: V2RoomReservationCoordinator) throws {
        guard !closed else { throw V2PolicyAuthorizationLifecycleError.closed }
        guard self.coordinator == nil else { throw V2PolicyAuthorizationLifecycleError.identityConflict }
        self.coordinator = coordinator
    }

    package func close() {
        closed = true
        // The coordinator's directory retains a local client capability back
        // to this inbound service. Break that cycle after ingress drains.
        // An already executing call retains its own coordinator until SQL ends.
        coordinator = nil
    }

    package func forwardPair(_ pair: V2ActorForwardPairWire, token: V2RoomActivationToken,
        deadline: ContinuousClock.Instant) async throws -> V2ActorForwardMessageResultWire {
        guard !closed else { throw V2RoomCallFailure.notAccepted(.retired) }
        guard let coordinator else { throw V2RoomCallFailure.notAccepted(.unavailable) }
        guard token.roomID == pair.targetRoomID, token.owner.shardID == shardID else {
            throw V2RoomCallFailure.notAccepted(.invalidRequest)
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
                if let code = v2ActorForwardPairBusinessFailure(error) {
                    return .committed(.init(sourceMessageID: pair.source.messageID,
                        targetRoomID: pair.targetRoomID, messageID: nil,
                        roomSequence: nil, errorCode: code))
                }
                return v2RoomDomainCompletion(error)
            }
        }
    }
}

private func v2ActorForwardPairBusinessFailure(_ error: any Error) -> String? {
    switch error {
    case V2RoomWriteStoreError.actorNotEligible: "FORBIDDEN"
    case V2RoomWriteStoreError.roomNotFound: "NOT_FOUND"
    case V2RoomWriteStoreError.actorMuted: "ACTOR_MUTED"
    case V2RoomWriteStoreError.roomFrozen: "ROOM_FROZEN"
    case V2RoomWriteStoreError.strangerMessageLimitReached: "RATE_LIMITED"
    case V2MediaStoreError.mediaUnavailable, V2MediaStoreError.mediaExpired,
         V2MediaStoreError.invalidStateTransition: "MEDIA_UNAVAILABLE"
    default: nil
    }
}
