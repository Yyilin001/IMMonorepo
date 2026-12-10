import FluentKit
import IMActorContracts

/// Created by the activation restoration boundary; never from client input.
package struct RoomSendInitialization: Sendable {
    let token: RoomActivationToken
    let kind: String
    let directState: DirectRoomSendAcceptanceMemory.State?
    var groupState: DirectRoomSendAcceptanceMemory.GroupState? = nil
}

/// Host owns activation validation. One SELECT reads the complete committed
/// business state in a statement snapshot, without a separate transaction.
package func restoreRoomSendInitialization(database: any Database, token: RoomActivationToken) async throws -> RoomSendInitialization {
    #if VolatileSendBenchmark
    if let held = try DirectRoomSendAcceptanceMemory.fixtureInitialization(token) { return held }
    #endif
    return try await withBoundedPostgresStatement(database: database,
        deadline: RoomSQLDeadline.boundedTransactionDeadline()) { sql in
        return try await DirectRoomSendAcceptanceMemory.readInitialization(sql: sql, token: token)
    }
}
