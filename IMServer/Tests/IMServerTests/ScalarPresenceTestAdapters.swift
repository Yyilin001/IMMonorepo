import Foundation
import IMCore
import IMServerContracts

// Only concrete spies opt into these scalar compositions. No protocol gets a default implementation.
func fixtureAdmitConnectionRefresh(store: any LivePresenceLeaseManaging, identity: AuthenticatedConnection, connectionID: UUID,
        publicationSuppressed: Bool, policy: AuthenticatedConnectionAdmissionPolicy, now: Date)
        async throws -> LivePresenceLeaseRefresh {
        let outcome = try await store.admitConnection(identity: identity, connectionID: connectionID,
            publicationSuppressed: publicationSuppressed, policy: policy, now: now)
        return .init(outcome: outcome, allowsOnlinePresence: try await store.allowsOnlinePresence(userID: identity.userID))
    }

func fixtureRenewConnections(store: any LivePresenceLeaseManaging,
        _ requests: [LivePresenceLeaseRenewalRequest]
    ) async throws -> [UUID: LivePresenceLeaseRefresh] {
        var refreshed: [UUID: LivePresenceLeaseRefresh] = [:]
        refreshed.reserveCapacity(requests.count)
        for request in requests {
            let outcome = try await store.renewConnection(
                identity: request.identity,
                connectionID: request.connectionID,
                now: request.now
            )
            let allowsOnlinePresence = try await store.allowsOnlinePresence(
                userID: request.identity.userID
            )
            refreshed[request.connectionID] = .init(
                outcome: outcome,
                allowsOnlinePresence: allowsOnlinePresence
            )
        }
        return refreshed
    }

func fixturePresenceBatch(store: any LiveActivityStore, _ requests: [PresenceObservationRequest], now: Date) async throws
        -> [PresenceObservationRequest: PresenceObservationOutcome] {
        guard requests.count <= 128 else { throw LiveActivityStoreError.corruptPersistenceState }
        let unique = Set(requests)
        guard unique.count <= 128 else { throw LiveActivityStoreError.corruptPersistenceState }
        var result: [PresenceObservationRequest: PresenceObservationOutcome] = [:]
        for request in unique {
            do {
                let value = try await store.presence(roomID: request.roomID, viewerUserID: request.viewerUserID, now: now)
                result[request] = value.targetUserID == request.targetUserID ? .observed(value) : .denied(.actorNotMember)
            } catch let error as LiveActivityStoreError {
                switch error {
                case .roomNotFound: result[request] = .denied(.roomNotFound)
                case .notDirectRoom: result[request] = .denied(.notDirectRoom)
                case .actorNotMember: result[request] = .denied(.actorNotMember)
                case .interactionBlocked: result[request] = .denied(.interactionBlocked)
                case .typingNotAllowed, .corruptPersistenceState: throw error
                }
            }
        }
        return result
    }
