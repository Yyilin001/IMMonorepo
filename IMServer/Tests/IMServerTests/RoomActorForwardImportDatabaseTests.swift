@testable import IMServerApplication
@testable import IMServerContracts
import FluentKit
import FluentPostgresDriver
import Foundation
import IMActorContracts
import IMCore
@testable import IMServer
@testable import IMServerInfrastructure
import SQLKit
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("D5 cross-owner export/import replay stays fenced to both owner turns",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ACTOR_D5_IMPORT_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func roomActorCrossOwnerImportFence() async throws {
        let sourceURL = try #require(ProcessInfo.processInfo.environment["IM_ACTOR_D5_SOURCE_DATABASE_URL"])
        let targetURL = try #require(ProcessInfo.processInfo.environment["IM_ACTOR_D5_TARGET_DATABASE_URL"])
        let resources = makeDatabaseTestResources()
        let targetID = DatabaseID(string: "d5-target")
        resources.databases.use(try .postgres(url: sourceURL, maxConnectionsPerEventLoop: 4), as: .psql, isDefault: true)
        resources.databases.use(try .postgres(url: targetURL, maxConnectionsPerEventLoop: 4), as: targetID)
        let sourceDB = resources.database(.psql), targetDB = resources.database(targetID)
        let sourceSQL = try #require(sourceDB as? any SQLDatabase)
        let targetSQL = try #require(targetDB as? any SQLDatabase)
        do {
            for sql in [sourceSQL, targetSQL] {
                guard try await sql.raw("SELECT to_regnamespace('im') IS NOT NULL AS value")
                    .first(decoding: D5ImportBool.self)?.value == false else {
                    throw TestConfigurationError.schemaAlreadyExists
                }
                try await installSchema(on: sql)
            }
            let targetUUID = UUID(), sourceRoom = RoomID(uuid: roomUUID)
            let targetRoom = RoomID(uuid: targetUUID)
            try await seedRoom(on: sourceSQL)
            try await seedRoom(roomID: targetUUID, shardID: "room-b", on: targetSQL)
            let oldNow = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try CapacityProfile(id: "standard", limits: .init(
                maxEligibleMembers: 10, maxCommandsPerWindow: 10, retryAfterSeconds: 1))
            let limits = try MessageCommandLimits(maxUTF8Bytes: 128)
            let send = SendMessageService(store: PolicyAuthorizedTestWriteStore(
                database: sourceDB, controlDatabase: sourceDB,
                store: PostgresRoomWriteStore(database: sourceDB), shardID: "room-a", epoch: 0),
                capacityProfile: profile, limits: limits, now: { oldNow })
            guard case .accepted(let message) = try await send.send(.init(roomID: sourceRoom,
                actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "remote source")) else {
                throw ForwardInboxError.corruptPersistenceState
            }
            try await targetSQL.raw("""
                UPDATE im.shard_admission_pools
                SET valid_until = CURRENT_TIMESTAMP + INTERVAL '1 hour'
                WHERE room_shard_id = 'room-b'
                """).run()
            try await withRoomActivation(database: sourceDB, roomID: sourceRoom) { sourceToken in
                try await withRoomActivation(database: targetDB, roomID: targetRoom,
                                             shardID: "room-b") { targetToken in
                    let exporter = try PostgresForwardExportStore(database: sourceDB)
                        .usingActivationToken(sourceToken)
                    let reference = try ForwardMessageReference(roomID: sourceRoom,
                        messageID: message.messageID, revision: .init(1))
                    guard case .export(let export) = try await exporter.prepareForDelivery(
                        actorUserID: senderID, operationID: .init(uuid: UUID()), source: reference,
                        sourceRoute: .init(shardID: "room-a", epoch: 0), targetRoomID: targetRoom,
                        targetRoute: .init(shardID: "room-b", epoch: 0), now: Date()) else {
                        throw ForwardExportError.corruptPersistenceState
                    }
                    let importExecutor = try RoomForwardDomainExecutor(database: targetDB,
                        token: targetToken, importExport: { export, token, instant in
                            try await PolicyAuthorizedTestWriteStore(database: targetDB,
                                controlDatabase: targetDB, store: PostgresRoomWriteStore(database: targetDB),
                                shardID: "room-b", epoch: 0, activationToken: token)
                                .importForwardExport(export, capacityProfile: profile, limits: limits,
                                    identifiers: try AcceptanceIDFactory().make(at: instant), now: instant)
                        })
                    let command = RoomForwardCommand.importExport(.init(domain: export))
                    let first = try await importExecutor.execute(command)
                    guard case .imported(.accepted(let id, let sequence)) = first else {
                        throw ForwardInboxError.corruptPersistenceState
                    }
                    #expect(sequence > 0)
                    #expect(try await importExecutor.execute(command) == first)
                    #expect(try await targetSQL.raw("""
                        SELECT count(*)::bigint AS value FROM im.messages
                        WHERE message_id = \(bind: id.uuidValue!) AND room_id = \(bind: targetUUID)
                        """).first(decoding: D5ImportCount.self)?.value == 1)
                    try await targetSQL.raw("""
                        UPDATE im.rooms SET owner_epoch = owner_epoch + 1
                        WHERE room_id = \(bind: targetUUID)
                        """).run()
                    await #expect(throws: RoomActorStateError.ownerChanged) {
                        _ = try await importExecutor.execute(command)
                    }
                    try await sourceSQL.raw("""
                        UPDATE im.rooms SET owner_epoch = owner_epoch + 1
                        WHERE room_id = \(bind: roomUUID)
                        """).run()
                    await #expect(throws: RoomActorStateError.ownerChanged) {
                        _ = try await exporter.prepareForDelivery(actorUserID: senderID,
                            operationID: .init(uuid: UUID()), source: reference,
                            sourceRoute: .init(shardID: "room-a", epoch: 0),
                            targetRoomID: targetRoom,
                            targetRoute: .init(shardID: "room-b", epoch: 0), now: Date())
                    }
                }
            }
            try await sourceSQL.raw("DROP SCHEMA im CASCADE").run()
            try await targetSQL.raw("DROP SCHEMA im CASCADE").run()
            try await resources.shutdown()
        } catch {
            try? await sourceSQL.raw("DROP SCHEMA IF EXISTS im CASCADE").run()
            try? await targetSQL.raw("DROP SCHEMA IF EXISTS im CASCADE").run()
            try? await resources.shutdown()
            throw error
        }
    }
}

private struct D5ImportBool: Decodable { let value: Bool }
private struct D5ImportCount: Decodable { let value: Int64 }
