import Foundation
import SQLKit
import FluentKit
import IMCore
@testable import IMServerInfrastructure
@testable import IMServer
import IMServerContracts
import IMServerApplication

// Plain fixture databases have no production pool metadata. Capacity is explicit.
extension DurableSendOperationOwnerBatcher {
    convenience init(fixtureStore store: PostgresMessageSendOperationStore,
        connectionCapacity: Int, capacityProfile: CapacityProfile,
        identifiers: AcceptanceIDFactory = .init(), now: @escaping @Sendable () -> Date,
        configuration: SendOperationSchedulingConfiguration, maximumRetainedBytes: Int) {
        self.init(store: store, configuration: configuration,
            maximumRetainedBytes: maximumRetainedBytes, resourceDemandLimit: connectionCapacity,
            scheduledConnection: { deadline, body in
                try await store.withMessageWriteConnection(deadline: deadline, body)
            }, scheduledExecute: { executor, prepared in
                try await executor.execute(prepared, capacityProfile, identifiers, now)
            })
    }
}

func fixtureMessageWriteDatabase(_ database: any Database, capacity: Int) throws -> EventLoopBalancedDatabase {
    // The fixture's message budget must not inherit every control-pool slot:
    // fixed workers retain these slots for their entire lifetime.
    return try .init(databases: [database], loanPolicy: .init(maximumConnections: capacity,
        reservedRenewalConnections: 0, maximumQueued: 128, maximumWait: .seconds(10)),
        sessionTimeouts: .default)
}

// Factory tests use the same policy owner and initialization path as production.
extension RoomServerOwnerResources {
    func usingFixturePolicyAuthorizations(controlDatabase: (any Database)? = nil, endpoint: String) throws -> Self {
        let control = controlDatabase ?? database
        let owners = PostgresPolicyOwnerDirectory(journal: .init(database: control),
            dispatcher: .init(database: control, projectionDelivery: DiscardingUserShardProjectionDelivery()))
        let policies = RoomPolicyAuthorizationService(roomDatabase: database, policyOwners: owners, endpoint: endpoint, maximumRooms: 4_096)
        return try usingPolicyAuthorizations(policies)
    }
}

func fixtureRoomPolicyAuthorizations(database: any Database, controlDatabase: (any Database)? = nil, endpoint: String = "fixture") -> RoomPolicyAuthorizationService {
    let control = controlDatabase ?? database
    let owners = PostgresPolicyOwnerDirectory(journal: .init(database: control),
        dispatcher: .init(database: control, projectionDelivery: DiscardingUserShardProjectionDelivery()))
    return RoomPolicyAuthorizationService(roomDatabase: database, policyOwners: owners,
        endpoint: endpoint, maximumRooms: 4_096)
}

extension RoomPolicyAuthorizationService {
    func fixtureSendPreparation(store: PostgresMessageSendOperationStore,
        now: @escaping @Sendable () -> Date) -> RoomSendPreparation {
        { commands, token, deadline in
            try await self.prepareOwnerBatches(store: store,
                requests: [.init(commands: commands, token: token, deadline: deadline)],
                now: now)[0].get()
        }
    }
}

/// Test composition for direct store calls: installs actual Policy Owner state.
func fixtureMessageSendOperationStore(database: any Database, writes: PostgresRoomWriteStore,
    clock: @escaping @Sendable () -> Date = Date.init,
    committedMessageObserver: (any CommittedMessageBatchObserving)? = nil,
    sendOperationMetrics: SendOperationBatchMetrics? = nil) -> PostgresMessageSendOperationStore {
    let policies = fixtureRoomPolicyAuthorizations(database: database)
    return .init(database: database, writes: writes.usingPolicyAuthorizations(policies), clock: clock,
        committedMessageObserver: committedMessageObserver, sendOperationMetrics: sendOperationMetrics)
}

// A same-database fixture uses the current explicit mute reader contract.
func fixturePushWakeStore(database: any Database,
    makeUUID: @escaping @Sendable () -> UUID = UUID.init) -> PostgresPushWakeStore {
    .init(database: database, makeUUID: makeUUID, conversationMuted: { room, user, now in
        guard let sql = database as? any SQLDatabase else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        return try await sql.raw("SELECT EXISTS (SELECT 1 FROM im.user_room_preferences WHERE room_id=\(bind: room) AND user_id=\(bind: user) AND mute_until>\(bind: now)) AS value")
            .first(decoding: FixturePushMuteRow.self)?.value == true
    })
}
private struct FixturePushMuteRow: Decodable { let value: Bool }

/// Explicit ownership for policy-mutating integration tests, including failure cleanup.
func withFixturePolicyOwners<Value: Sendable>(database: any Database,
    projectionDelivery: any UserShardProjectionDelivering,
    _ body: (PostgresPolicyOwnerDirectory) async throws -> Value) async throws -> Value {
    let owners = PostgresPolicyOwnerDirectory(journal: .init(database: database),
        dispatcher: .init(database: database, projectionDelivery: projectionDelivery))
    do {
        let result = try await body(owners)
        await owners.shutdown()
        return result
    } catch {
        await owners.shutdown()
        throw error
    }
}

/// The current baseline rejects the retired rejection ledger instead of keeping an empty table.
func retiredDirectDenialTableIsAbsent(on sql: any SQLDatabase) async throws -> Bool {
    struct Row: Decodable { let absent: Bool }
    guard let row = try await sql.raw("SELECT to_regclass('im.direct_message_denials') IS NULL AS absent")
        .first(decoding: Row.self) else { return false }
    return row.absent
}
