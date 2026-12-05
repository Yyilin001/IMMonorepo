@testable import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import SQLKit
import Testing
@testable import IMServerInfrastructure

/// Observes authority and freezes the immutable owner gate once. Replay callers
/// retain the returned command; they never prepare another gate for that ID.
func freezeMessageModerationFixture(database: any Database, roomID: RoomID, actorUserID: UserID,
    operationID: ModerationOperationID, messageID: MessageID, reasonCode: ModerationReasonCode,
    now: Date, ownerRoute: RoomShardRoute? = nil) async throws -> MessageModerationCommand {
    guard let sql = database as? any SQLDatabase,
          let milliseconds = UInt64(exactly: try gatewayMilliseconds(now)),
          milliseconds > 0, milliseconds <= UInt64(Int64.max)-120_000 else {
        throw MessageModerationValidationError.invalidIntent
    }
    if let ownerRoute { try await requireRoomOwner(roomID: roomID.uuidValue!, route: ownerRoute, sql: sql) }
    let route = try #require(try await sql.raw("SELECT room_shard_id AS shard, owner_epoch AS epoch FROM im.rooms WHERE room_id=\(bind: roomID.uuidValue!)").first(decoding: MessageModerationFixtureRoute.self))
    return try await withRoomActivation(database: database, roomID: roomID,
        shardID: ownerRoute?.shardID ?? route.shard, epoch: ownerRoute.map { Int64($0.epoch) } ?? route.epoch) { token in
        let store = PostgresMessageModerationOperationStore(database: database, clock: { now })
        let baseline = try await store.baseline(.init(roomID: roomID, actorUserID: actorUserID, messageID: messageID), token: token)
        let intent = try MessageModerationIntent(roomID: roomID, actorUserID: actorUserID,
            operationID: operationID, messageID: messageID, reasonCode: reasonCode,
            expectedMessageRevision: baseline.messageRevision, expectedMembershipRevision: baseline.membershipRevision,
            confirmedUntilMilliseconds: milliseconds+120_000)
        guard case .admitted(let gate) = try await store.admit(intent, token: token) else {
            throw MessageModerationValidationError.invalidAdmission
        }
        return try .init(intent: intent, admission: gate)
    }
}

func submitMessageModerationFixture(database: any Database, command: MessageModerationCommand,
    profile: CapacityProfile, eventID: EventID, now: Date,
    ownerRoute: RoomShardRoute? = nil) async throws -> MessageModerationRecoveryResult {
    guard let sql = database as? any SQLDatabase else { throw MessageModerationValidationError.invalidIntent }
    if let ownerRoute { try await requireRoomOwner(roomID: command.intent.roomID.uuidValue!, route: ownerRoute, sql: sql) }
    let route = try #require(try await sql.raw("SELECT room_shard_id AS shard, owner_epoch AS epoch FROM im.rooms WHERE room_id=\(bind: command.intent.roomID.uuidValue!)").first(decoding: MessageModerationFixtureRoute.self))
    return try await withRoomActivation(database: database, roomID: command.intent.roomID,
        shardID: ownerRoute?.shardID ?? route.shard, epoch: ownerRoute.map { Int64($0.epoch) } ?? route.epoch) { token in
        try await PostgresMessageModerationOperationStore(database: database, clock: { now })
            .submit(command, token: token, capacityProfile: profile, eventID: eventID)
    }
}

private struct MessageModerationFixtureRoute: Decodable { let shard: String; let epoch: Int64 }
