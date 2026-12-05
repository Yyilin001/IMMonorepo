import Foundation
import IMActorContracts
import IMCore
import IMServerContracts

/// Full subscription identity. A topic alone cannot identify a connection's
/// authority, and a connection ID alone cannot identify a subscription lifetime.
struct RealtimeRecoveryKey: Hashable, Sendable {
    let connection: UUID
    let kind: RealtimeTopicKind
    let id: String

    init(connection: UUID, kind: RealtimeTopicKind, id: String) {
        self.connection = connection; self.kind = kind
        // Local scopes use domain UUID spelling; incoming normalized SQL topic
        // keys must locate the same scope without changing its wire lifecycle.
        self.id = UUID(uuidString: id)?.uuidString ?? id
    }

    var wireScope: IMRealtimeCoverage.Scope {
        switch kind {
        case .userSync: .account
        case .roomEvents: .room
        case .userPresence: .presence
        case .roomTyping: .typing
        }
    }
}

/// A snapshot from the identity owner, not a second mutable connection index.
/// Every consumer must revalidate its captured lifecycle after an await.
struct RealtimeRecoveryConnectionContext: Sendable {
    let handle: ConnectionDirectory.Handle
    let accountScope: UUID?
    let registeredAt: ContinuousClock.Instant

    init(handle: ConnectionDirectory.Handle, accountScope: UUID?,
         registeredAt: ContinuousClock.Instant = .now) {
        self.handle = handle
        self.accountScope = accountScope
        self.registeredAt = registeredAt
    }
}

/// Prepared permission result carries its original absolute expiry across the
/// outbound handoff. Retention never refreshes the observation's authority.
struct PreparedPresenceHandoff: Sendable {
    let connection: UUID
    let lifecycle: UInt64
    let generation: UInt64
    let request: PresenceObservationRequest
    let stream: GatewayByteStream
    let state: PresenceState
    let deadline: ContinuousClock.Instant
}

/// Recovery can request a prepared observation, but it
/// cannot mutate connection indexes. Scope compensation uses the original
/// lifecycle and account owner; late work must not release a successor owner.
struct RealtimeRecoveryPorts: Sendable {
    let preparePresence: @Sendable (RealtimeRecoveryKey, UInt64, UInt64) async throws -> PreparedPresenceHandoff
    let compensateScope: @Sendable (RealtimeRecoveryKey, UInt64, UUID?, UserID) async -> Void
}
