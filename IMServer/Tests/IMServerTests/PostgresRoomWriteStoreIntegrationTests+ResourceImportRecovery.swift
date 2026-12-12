@testable import IMServerApplication
@testable import IMServerContracts
@testable import IMServerInfrastructure
import FluentKit
import Foundation
import IMCore
import PostgresNIO
import SQLKit
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("resource import recovery acknowledges a committed source release across distinct owner databases",
          .enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"
            && ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_URL"] != nil
            && ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_SECONDARY_DATABASE_URL"] != nil))
    func resourceImportRecoversAcrossOwnerDatabases() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { sourceDB, targetDB, sourceSQL, targetSQL, _ in
            let identityQuery: SQLQueryString = "SELECT ROW(current_database(), inet_server_addr(), inet_server_port())::text AS value"
            let sourceIdentity = try #require(try await sourceSQL.raw(identityQuery).first(decoding: ImportRecoveryDatabaseIdentity.self))
            let targetIdentity = try #require(try await targetSQL.raw(identityQuery).first(decoding: ImportRecoveryDatabaseIdentity.self))
            #expect(sourceIdentity.value != targetIdentity.value)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("resource-import-two-owners-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let image = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="))
            let f = try await ResourcePlacementTestFixture(database: sourceDB, root: root, bytes: image)
            try await sourceSQL.raw("UPDATE im.resource_catalog SET home_kind='room',home_id=\(bind: f.room.uuidValue!),usage_kind='message_attachment' WHERE media_id=\(bind: f.media.uuidValue!)").run()
            let fixtureService = try await f.imports()
            let fixtureStore = try #require(fixtureService.persistence as? PostgresResourceImportStore)
            let resolve: @Sendable (ResourceHome, ResourceUsage?, UserID, DeviceID) async throws -> PostgresResourceLifecycleStore = { home, _, _, _ in
                if home == .room(f.room) { return .init(database: sourceDB, authorize: { _ in }) }
                return .init(database: targetDB, authorize: { _ in })
            }
            let sourceResolver = ResourceImportSourceResolver(controlDatabase: targetDB,
                rooms: ImportRecoveryRouter(source: f.room), ownerDatabases: ["identity": sourceDB, "target": targetDB],
                authorization: fixtureStore.sources.authorization,
                avatarAuthorization: { _, _, _, _, _ in throw MediaStoreError.downloadNotAuthorized })
            let persistence = PostgresResourceImportStore(resolve: resolve, sources: sourceResolver,
                recoveryDatabases: ["identity": sourceDB, "target": targetDB])
            let resources = try ResourceService(resolve: { home, usage, actor, device in
                try await resolve(home, usage, actor, device)
            }, registry: f.registry, transports: Array(fixtureService.transports.values),
                maximumBytes: 1_000_000, supportsAvatars: true, allocate: { _ in try f.target.allocate() })
            let service = ResourceImportService(resources: resources, resolve: { home, usage, actor, device in
                try await resolve(home, usage, actor, device)
            }, persistence: persistence, registry: f.registry, transports: Array(fixtureService.transports.values))
            let request = try ResourceImportRequest(operationID: .init(uuid: UUID()),
                source: f.request(variant: false).source, targetUsage: .messageAttachment(.init(uuid: UUID())), targetMediaID: .init(uuid: UUID()))

            // Fail the actual target acknowledgement statement after the source transaction commits.
            try await targetSQL.raw("""
                CREATE FUNCTION im.reject_test_import_release_ack() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN
                    RAISE EXCEPTION 'injected target acknowledgement failure'
                        USING ERRCODE='23514', CONSTRAINT='test_import_source_release_ack';
                END;
                $$
                """).run()
            try await targetSQL.raw("""
                CREATE TRIGGER reject_test_import_release_ack BEFORE UPDATE OF source_released_at
                ON im.resource_imports FOR EACH ROW WHEN (NEW.source_released_at IS NOT NULL)
                EXECUTE FUNCTION im.reject_test_import_release_ack()
                """).run()
            do {
                _ = try await service.create(request, actor: f.user, device: f.device)
                Issue.record("target acknowledgement unexpectedly succeeded despite its injected failure")
                return
            } catch let failure as PSQLError {
                try #require(failure.serverInfo?[.sqlState] == "23514")
                try #require(failure.serverInfo?[.constraintName] == "test_import_source_release_ack")
            }
            let released = try await f.hold(request).released
            #expect(released != nil)
            #expect(try await sourceSQL.raw("SELECT 1 FROM im.resource_import_source_closures WHERE actor_user_id=\(bind: f.user.uuidValue!) AND operation_id=\(bind: request.operationID.uuidValue!)").first() != nil)
            let unacknowledged = try #require(try await targetSQL.raw("SELECT state,source_released_at AS released FROM im.resource_imports WHERE operation_id=\(bind: request.operationID.uuidValue!)").first(decoding: CrossOwnerImportRecoveryState.self))
            #expect(unacknowledged.state == "processing" && unacknowledged.released == nil)
            #expect(try await targetSQL.raw("SELECT 1 FROM im.resource_upload_sessions WHERE media_id=\(bind: request.targetMediaID.uuidValue!) AND state='completed'").first() != nil)
            #expect(try await persistence.recoveryCandidates(ownerID: "target", limit: 100).contains { $0.request.operationID == request.operationID })
            #expect(try await targetSQL.raw("SELECT 1 FROM im.resource_import_holds WHERE operation_id=\(bind: request.operationID.uuidValue!)").first() == nil)
            #expect(try await sourceSQL.raw("SELECT 1 FROM im.resource_imports WHERE operation_id=\(bind: request.operationID.uuidValue!)").first() == nil)

            try await targetSQL.raw("DROP TRIGGER reject_test_import_release_ack ON im.resource_imports").run()
            try await targetSQL.raw("UPDATE im.media_objects SET state='available' WHERE media_id=\(bind: request.targetMediaID.uuidValue!)").run()
            let reads = await f.source.reads
            try await service.runOnce(ownerID: "target")
            #expect(try await f.hold(request).released == released)
            #expect(await f.source.reads == reads)
            let acknowledged = try #require(try await targetSQL.raw("SELECT state,source_released_at AS released FROM im.resource_imports WHERE operation_id=\(bind: request.operationID.uuidValue!)").first(decoding: CrossOwnerImportRecoveryState.self))
            #expect(acknowledged.state == "ready" && acknowledged.released != nil)
            #expect(try await persistence.recoveryCandidates(ownerID: "target", limit: 100).contains { $0.request.operationID == request.operationID } == false)
        }
    }
}

private struct ImportRecoveryDatabaseIdentity: Decodable { let value: String }
private struct CrossOwnerImportRecoveryState: Decodable { let state: String; let released: Date? }

private struct ImportRecoveryRouter: RoomShardRouting {
    let source: RoomID
    func route(for roomID: RoomID) async throws -> RoomShardRoute {
        try .init(shardID: roomID == source ? "identity" : "target", epoch: 1)
    }
}
