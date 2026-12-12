@testable import IMServerApplication
@testable import IMServerContracts
@testable import IMServerInfrastructure
import Crypto
import FluentKit
import FluentPostgresDriver
import Foundation
import IMCore
import SQLKit
import Testing

@Suite(.serialized)
struct ResourceLifecycleReviewRegressionTests {
    @Test("client dimensions remain declarations until measured facts match",
          .enabled(if: ProcessInfo.processInfo.environment["IM_RESOURCE_TEST_DATABASE_URL"] != nil), arguments: [true, false])
    func declaredImageDimensions(match: Bool) async throws {
        try await withFixture { f in
            let request = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: f.media, usage: .userAvatar,
                contentType: "image/png", byteCount: Int64(f.bytes.count),
                checksum: .init(sha256WireBytes: f.digest),
                clientImageDimensions: .init(width: match ? 300 : 1, height: match ? 160 : 1))
            let actual = try await scanUpload(request, in: f, transformer: MeasuredMetadataTransformer())
            #expect(actual.state == (match ? "available" : "failed"))
            #expect(actual.width == (match ? 300 : nil) && actual.height == (match ? 160 : nil))
        }
    }

    @Test("chat image uploads publish only the supplied previews and never measure the original",
          .enabled(if: ProcessInfo.processInfo.environment["IM_RESOURCE_TEST_DATABASE_URL"] != nil),
          arguments: ["provided", "missing", "cancel"])
    func clientImagePreviews(mode: String) async throws {
        let previews = try reviewJPEGPreviews()
        let thumbnail = previews.thumbnailJPEG, poster = previews.posterJPEG
        let provided = mode != "missing"
        try await withFixture(bytes: poster) { f in
            let request = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
                usage: .messageAttachment(f.room), contentType: "image/jpeg", byteCount: Int64(f.bytes.count),
                checksum: .init(sha256WireBytes: f.digest), clientImageDimensions: .init(width: 18, height: 32),
                clientPreviews: provided ? .init(thumbnailJPEG: thumbnail, posterJPEG: poster) : nil)
            let imports = try await f.imports()
            let service = imports.resources
            let declaration = try request.uploadDeclaration()
            let session = try await service.create(declaration, actor: f.user, device: f.device)
            let id = try #require(request.mediaID.uuidValue)
            if provided {
                await #expect(throws: ResourceValidationError.invalidUploadRequest) {
                    _ = try await service.create(request, actor: f.user, device: f.device)
                }
                guard case .supply = try await service.previews(.init(session: session), actor: f.user, device: f.device)
                else { Issue.record("missing local preview target"); return }
                let other = try ResourceClientPreviews(thumbnailJPEG: poster, posterJPEG: poster)
                await #expect(throws: ResourceProviderError.integrityMismatch) {
                    _ = try await service.previews(.init(session: session, previews: other), actor: f.user, device: f.device)
                }
                for _ in 0..<2 {
                    guard case .stored = try await service.previews(.init(session: session, previews: previews), actor: f.user, device: f.device)
                    else { Issue.record("missing preview receipt"); return }
                }
            }
            let replay = try await service.create(declaration, actor: f.user, device: f.device)
            #expect(replay.locator == session.locator)
            if mode == "cancel" {
                _ = try await service.cancel(.init(locator: session.locator, generation: session.generation), actor: f.user, device: f.device)
                await #expect(throws: ResourceProviderError.preconditionFailed) {
                    _ = try await service.previews(.init(session: session, previews: previews), actor: f.user, device: f.device)
                }
            } else {
                let transport = try #require(imports.transports[f.target.binding])
                try await transport.importBytes(mediaID: request.mediaID, contentType: request.contentType, byteCount: request.byteCount,
                    bytes: f.localSource.read(f.old))
                _ = try await service.finalize(.init(locator: session.locator, generation: session.generation), actor: f.user, device: f.device)
                let variants = ResourceVariantProcessor(database: f.database, registry: f.registry, transformer: nil,
                    allocate: { _ in throw ResourceProviderError.configurationInvalid })
                let scanner = PlacementMediaScanner(database: f.database, registry: f.registry, scanner: AcceptingReviewScanner(), variants: variants)
                try await f.sql.raw("UPDATE im.media_scan_outbox SET created_at=TIMESTAMPTZ '1899-01-01' WHERE media_id=\(bind: id)").run()
                let worker = try MediaScanWorker(store: PostgresMediaScanStore(database: f.database), provider: scanner)
                #expect(try await worker.runOnce(limit: 1).completedCount == 1)
                #expect(try await f.sql.raw("SELECT 1 FROM im.media_objects WHERE media_id=\(bind: id) AND state='available'").first() != nil)
                let rows = try await f.sql.raw("""
                    SELECT recipe,size,state,byte_count AS bytes,sha256
                    FROM im.resource_variants WHERE media_id=\(bind: id) ORDER BY size
                    """).all(decoding: ReviewVariant.self)
                #expect(rows.map(\.size) == (provided ? [320, 1280] : []))
                for (variant, data) in zip(rows, [thumbnail, poster]) {
                    #expect(variant.recipe == "preview" && variant.state == "ready")
                    #expect(variant.bytes == Int64(data.count))
                    #expect(variant.sha256 == Data(SHA256.hash(data: data)))
                }
            }
            // The fixture also has a second placement, but its target binding
            // belongs only to the new upload. The session must stop pinning it.
            let required = try await ResourceStorageReadiness.referencedBindings(database: f.database)
            #expect(required.contains(f.target.binding))
            let purge = PlacementMediaPurger(database: f.database, registry: f.registry, uploads: PreviewStagingPurge(imports: imports))
            try await purge.purge(mediaID: request.mediaID)
            try await purge.purge(mediaID: request.mediaID)
            let remaining = try await ResourceStorageReadiness.referencedBindings(database: f.database)
            #expect(!remaining.contains(f.target.binding))
            let afterPurge = try await service.create(declaration, actor: f.user, device: f.device)
            #expect(afterPurge.locator == session.locator)
            #expect(try await f.sql.raw("""
                SELECT 1 FROM im.resource_upload_sessions WHERE media_id=\(bind: id)
                  AND request_json->'clientPreviews' IS NULL AND NOT staging_cleanup_pending
                  AND request_json::text NOT LIKE '%thumbnailJPEG%' AND request_json::text NOT LIKE '%posterJPEG%'
                """).first() != nil)
            #expect(try await f.sql.raw("SELECT 1 FROM im.resource_variants WHERE media_id=\(bind: id) AND state<>'deleted'").first() == nil)
        }
    }

    private func scanUpload(_ request: ResourceUploadRequest, in f: ResourcePlacementTestFixture,
                            transformer: any ResourceTransformer) async throws -> MeasuredMetadataState {
        try await enqueueUpload(request, in: f)
        let variants = ResourceVariantProcessor(database: f.database, registry: f.registry,
            transformer: transformer, allocate: { _ in try f.localSource.allocate() })
        let scanner = PlacementMediaScanner(database: f.database, registry: f.registry, scanner: AcceptingReviewScanner(), variants: variants)
        let worker = try MediaScanWorker(store: PostgresMediaScanStore(database: f.database), provider: scanner)
        #expect(try await worker.runOnce(limit: 1).completedCount == 1)
        return try #require(try await f.sql.raw("""
            SELECT m.state,c.pixel_width AS width,c.pixel_height AS height
            FROM im.media_objects m JOIN im.resource_catalog c USING(media_id) WHERE m.media_id=\(bind: f.media.uuidValue!)
            """).first(decoding: MeasuredMetadataState.self))
    }

    @Test("image admission matches processing policy and permanent decoding failures terminate scanning",
          .enabled(if: ProcessInfo.processInfo.environment["IM_RESOURCE_TEST_DATABASE_URL"] != nil),
          arguments: ["invalid-image", "too-large", "transient"])
    func imagePolicy(mode: String) async throws {
        try await withFixture { f in
            let imports = try await f.imports()
            let limit = LocalResourceTransformer.maximumInputBytes
            let service = try ResourceService(resolve: imports.resolve, registry: f.registry,
                transports: Array(imports.transports.values), maximumBytes: limit * 2,
                maximumImageBytes: limit, allocate: { _ in try f.target.allocate() })
            let capability = try service.capabilities()
            #expect(capability.maximumImageBytes == min(capability.maximumBytes, limit))
            let request = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
                usage: .messageAttachment(f.room), contentType: "image/png", byteCount: limit + 1,
                checksum: .init(value: String(repeating: "a", count: 64)))
            await #expect(throws: ResourceProviderError.unsupportedCapability) {
                _ = try await service.create(request, actor: f.user, device: f.device)
            }
            #expect(try await f.sql.raw("SELECT 1 FROM im.resource_upload_sessions WHERE media_id=\(bind: request.mediaID.uuidValue!)").first() == nil)

            try await f.sql.raw("UPDATE im.media_objects SET state='scanning' WHERE media_id=\(bind: f.media.uuidValue!)").run()
            try await f.sql.raw("INSERT INTO im.media_scan_outbox(media_id,state,created_at) VALUES(\(bind: f.media.uuidValue!),'pending',TIMESTAMPTZ '1900-01-01')").run()
            if mode == "too-large" {
                // A legacy upload accepted before the new admission policy still needs terminal closure.
                try await f.sql.raw("UPDATE im.resource_blob_placements SET byte_count=\(bind: limit + 1) WHERE media_id=\(bind: f.media.uuidValue!)").run()
            }
            let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let local = try LocalResourceTransformer(executable: package.appendingPathComponent(".build/debug/IMResourceImageWorker"),
                temporaryDirectory: f.root.appendingPathComponent("processing"))
            let transformer: any ResourceTransformer = mode == "transient" ? UnavailableImageTransformer() : local
            let variants = ResourceVariantProcessor(database: f.database, registry: f.registry,
                transformer: transformer, allocate: { _ in try f.localSource.allocate() })
            let scanner = PlacementMediaScanner(database: f.database, registry: f.registry,
                scanner: AcceptingReviewScanner(), variants: variants)
            let worker = try MediaScanWorker(store: PostgresMediaScanStore(database: f.database), provider: scanner)
            let report = try await worker.runOnce(limit: 1)
            let row = try #require(try await f.sql.raw("""
                SELECT media.state AS media, outbox.state AS job
                FROM im.media_objects media JOIN im.media_scan_outbox outbox USING(media_id)
                WHERE media_id=\(bind: f.media.uuidValue!)
                """).first(decoding: ReviewScanState.self))
            if mode == "transient" {
                #expect(report.releasedCount == 1 && row.media == "scanning" && row.job == "pending")
            } else {
                #expect(report.completedCount == 1 && row.media == "failed" && row.job == "completed")
            }
        }
    }

    @Test("terminal scans close before provider I/O and after a concurrent purge",
          .enabled(if: ProcessInfo.processInfo.environment["IM_RESOURCE_TEST_DATABASE_URL"] != nil))
    func terminalScanClosure() async throws {
        try await withFixture { f in
            let now = Date()
            let scans = PostgresMediaScanStore(database: f.database)
            try await f.sql.raw("INSERT INTO im.media_scan_outbox(media_id,state,next_attempt_at,created_at) VALUES(\(bind: f.media.uuidValue!),'pending',\(bind: now.addingTimeInterval(600)),TIMESTAMPTZ '1900-01-01')").run()
            // Available media is terminal for this scan, even when its retry delay has not elapsed.
            let leases = try await scans.claimPending(now: now, leaseDuration: 30, limit: 1)
            #expect(!leases.contains { $0.mediaID == f.media })
            #expect(try await f.sql.raw("SELECT 1 FROM im.media_scan_outbox WHERE media_id=\(bind: f.media.uuidValue!) AND state='completed'").first() != nil)
            try await f.sql.raw("DELETE FROM im.media_scan_outbox WHERE media_id=\(bind: f.media.uuidValue!)").run()
            try await f.sql.raw("UPDATE im.media_objects SET state='scanning' WHERE media_id=\(bind: f.media.uuidValue!)").run()
            try await f.sql.raw("INSERT INTO im.media_scan_outbox(media_id,state,created_at) VALUES(\(bind: f.media.uuidValue!),'pending',TIMESTAMPTZ '1900-01-01')").run()
            let worker = try MediaScanWorker(store: scans, provider: PurgingReviewScanner(sql: f.sql), now: { now })
            _ = try await worker.runOnce(limit: 1)
            #expect(try await f.sql.raw("SELECT 1 FROM im.media_scan_outbox WHERE media_id=\(bind: f.media.uuidValue!) AND state='completed' AND next_attempt_at IS NULL AND claim_token IS NULL").first() != nil)
        }
    }

    private func withFixture(bytes: Data? = nil, _ body: (ResourcePlacementTestFixture) async throws -> Void) async throws {
        let resources = makeDatabaseTestResources()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resource-review-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            resources.databases.use(try .postgres(url: #require(ProcessInfo.processInfo.environment["IM_RESOURCE_TEST_DATABASE_URL"])), as: .psql, isDefault: true)
            let database = resources.database(.psql)
            let fixture = if let bytes {
                try await ResourcePlacementTestFixture(database: database, root: root, bytes: bytes)
            } else {
                try await ResourcePlacementTestFixture(database: database, root: root)
            }
            try await body(fixture)
            try await resources.shutdown()
        } catch { try? await resources.shutdown(); throw error }
    }
}

private struct ReviewScanState: Decodable { let media: String; let job: String }
private struct ReviewVariant: Decodable { let recipe: String; let size: Int; let state: String; let bytes: Int64; let sha256: Data }
private struct MeasuredMetadataState: Decodable { let state: String; let width: Int?; let height: Int? }
/// SQL/publication test boundary; decoder behavior is tested with the real worker separately.
private struct MeasuredMetadataTransformer: ResourceTransformer {
    func transform(input: StoredObjectFacts, recipe: ResourceRecipe, outputs: [Int: StoredObjectReference], registry: ResourceStorageRegistry) async throws -> [ResourceTransformOutput] {
        var result: [ResourceTransformOutput] = []
        for (size, reference) in outputs {
            let facts = try await registry.storage(for: reference.binding).write(reference, byteCount: input.byteCount,
                sha256: input.sha256, bytes: registry.storage(for: input.reference.binding).read(input.reference))
            result.append(try .init(size: size, facts: facts, sourceDimensions: .init(width: 300, height: 160)))
        }
        return result
    }
}
private struct AcceptingReviewScanner: ResourceScanner {
    func scan(_ input: StoredObjectFacts, storage: any ObjectStorage) async throws -> ResourceScanReceipt {
        try .init(input: input, policyVersion: "review-policy", engineVersion: "review-engine", result: .passed)
    }
}
private actor UnavailableImageTransformer: ResourceTransformer {
    private(set) var calls = 0
    func transform(input: StoredObjectFacts, recipe: ResourceRecipe, outputs: [Int: StoredObjectReference],
                   registry: ResourceStorageRegistry) async throws -> [ResourceTransformOutput] {
        calls += 1
        throw ResourceProviderError.temporarilyUnavailable
    }
}
private struct PurgingReviewScanner: MediaScanProvider {
    let sql: any SQLDatabase
    func scan(mediaID: MediaID) async throws -> MediaScanResult {
        try await sql.raw("UPDATE im.media_objects SET state='expired' WHERE media_id=\(bind: mediaID.uuidValue!)").run()
        try await sql.raw("DELETE FROM im.resource_blob_placements WHERE media_id=\(bind: mediaID.uuidValue!)").run()
        throw ResourceProviderError.notFound
    }
}

func reviewJPEGPreviews() throws -> ResourceClientPreviews {
    try .init(thumbnailJPEG: #require(Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAAQAAkBAREA/8QAFQABAQAAAAAAAAAAAAAAAAAAAAX/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/9oACAEBAAA/AKAD/9k=")),
              posterJPEG: #require(Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAAgABIBAREA/8QAFQABAQAAAAAAAAAAAAAAAAAAAAX/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/9oACAEBAAA/AKAAAAP/2Q==")))
}

private struct PreviewStagingPurge: MediaPurgeProvider {
    let imports: ResourceImportService
    func purge(mediaID: MediaID) async throws {
        for transport in imports.transports.values { try await transport.abort(mediaID: mediaID) }
    }
}

extension ResourceLifecycleReviewRegressionTests {
    private func enqueueUpload(_ request: ResourceUploadRequest, in f: ResourcePlacementTestFixture) async throws {
        let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        let placement = String(decoding: try JSONEncoder().encode(f.old), as: UTF8.self)
        try await f.sql.raw("DELETE FROM im.resource_variants WHERE media_id=\(bind: f.media.uuidValue!)").run()
        try await f.sql.raw("""
            INSERT INTO im.resource_upload_sessions(session_id,media_id,home_kind,home_id,actor_user_id,device_id,operation_id,
                request_json,state,storage_binding_id,storage_configuration_revision,placement_json,expires_at,created_at,updated_at)
            SELECT m.upload_session_id,m.media_id,c.home_kind,c.home_id,m.owner_user_id,
                \(bind: f.device.uuidValue!),\(bind: request.operationID.uuidValue!),\(bind: json)::jsonb,'completed',
                \(bind: f.old.binding.id),\(bind: f.old.binding.configurationRevision),\(bind: placement)::jsonb,
                m.expires_at,clock_timestamp(),clock_timestamp()
            FROM im.media_objects m JOIN im.resource_catalog c USING(media_id) WHERE m.media_id=\(bind: f.media.uuidValue!)
            """).run()
        try await f.sql.raw("""
            UPDATE im.media_objects SET state='scanning',content_type=\(bind: request.contentType)
            WHERE media_id=\(bind: f.media.uuidValue!)
            """).run()
        try await f.sql.raw("INSERT INTO im.media_scan_outbox(media_id,state,created_at) VALUES(\(bind: f.media.uuidValue!),'pending',TIMESTAMPTZ '1900-01-01')").run()
    }

    @Test("resource queue workers and durable metrics visit control and room stores exactly once",
          .enabled(if: ProcessInfo.processInfo.environment["IM_RESOURCE_TEST_DATABASE_URL"] != nil
            && ProcessInfo.processInfo.environment["IM_RESOURCE_FORWARD_TARGET_DATABASE_URL"] != nil))
    func separateResourceStores() async throws {
        try await withFixture { f in
            try await withDatabaseTestResources { control in
                let url = try #require(ProcessInfo.processInfo.environment["IM_RESOURCE_FORWARD_TARGET_DATABASE_URL"])
                control.databases.use(try .postgres(url: url), as: .psql, isDefault: true)
                let main = control.database(.psql)
                // Synthetic keys keep database credentials out of assertion output.
                let primary = "postgres://localhost/control", room = "postgres://localhost/room"
                let storage = try FixedShardSources(primaryURL: primary,
                    roomJSON: ServerJSON.encodeString([
                        ["shard_id": "primary", "database_url": primary, "schema": "im"],
                        ["shard_id": "room-a", "database_url": room, "schema": "im"],
                        ["shard_id": "room-b", "database_url": room, "schema": "im"]]),
                    userJSON: nil, defaultRoomID: "primary", defaultBucket: "users-primary")
                let stores = try ResourceMaintenanceStore.resolve(storage: storage, controlURL: primary) {
                    $0 == primary ? main : f.database
                }
                try #require(stores.map(\.id) == [primary, room])
                #expect(throws: ResourceProviderError.configurationInvalid) {
                    try ResourceMaintenanceStore.resolve(storage: storage, controlURL: primary) {
                        $0 == primary ? main : nil
                    }
                }
                let controlMetrics = PostgresDurableWorkMetricsSource(database: main, includesUserShardMetrics: false)
                let roomMetrics = PostgresResourceQueueMetricsSource(database: stores[1].database)
                let metrics = AggregateDurableWorkMetricsSource(sources: [controlMetrics, roomMetrics])
                let before = await metrics.durableWorkMetricsSnapshot()
                try #require(before.isAvailable)
                let request = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: f.media,
                    usage: .messageAttachment(f.room), contentType: "image/png", byteCount: Int64(f.bytes.count),
                    checksum: .init(sha256WireBytes: f.digest))
                try await f.sql.raw("""
                    UPDATE im.resource_catalog SET home_kind='room',home_id=\(bind: f.room.uuidValue!),usage_kind='message_attachment'
                    WHERE media_id=\(bind: f.media.uuidValue!)
                    """).run()
                try await enqueueUpload(request, in: f)
                let queued = await metrics.durableWorkMetricsSnapshot()
                #expect(queued.readyMediaScans == before.readyMediaScans + 1)
                #expect(queued.oldestUnfinishedMediaScanAgeSeconds > 86_400)
                #expect(renderPrometheusDurableWorkMetrics(queued).contains(
                    "im_media_scan_oldest_unfinished_age_seconds \(queued.oldestUnfinishedMediaScanAgeSeconds)"))
                let worker = try stores[1].scanWorker(registry: f.registry, scanner: AcceptingReviewScanner(),
                    transformer: nil, mediaProbe: nil, allocate: { _ in try f.localSource.allocate() })
                #expect(try await worker.runOnce(limit: 1).completedCount == 1)
                #expect(try await f.sql.raw("""
                    SELECT 1 FROM im.media_objects m JOIN im.media_scan_outbox q USING(media_id)
                    WHERE m.media_id=\(bind: f.media.uuidValue!) AND m.state='available' AND q.state='completed'
                    """).first() != nil)
                let drained = await metrics.durableWorkMetricsSnapshot()
                #expect(drained.isAvailable)
                // A claim can also close terminal rows left by other jobs. The
                // new job must have left the queue and neither store may gain work.
                #expect(drained.readyMediaScans <= before.readyMediaScans)
                #expect(drained.readyMediaPurges == before.readyMediaPurges)
            }
        }
    }
}
