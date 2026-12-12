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
    @Test("avatars publish exactly two client renditions atomically",
          .enabled(if: ProcessInfo.processInfo.environment["IM_RESOURCE_TEST_DATABASE_URL"] != nil),
          arguments: [true, false])
    func clientAvatarRenditions(complete: Bool) async throws {
        let images = try avatarTestPreviews()
        try await withFixture(bytes: images.posterJPEG) { f in
            let request = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
                usage: .userAvatar, contentType: "image/jpeg", byteCount: Int64(f.bytes.count),
                checksum: .init(sha256WireBytes: f.digest), clientImageDimensions: images.posterDimensions,
                clientPreviews: images)
            let imports = try await f.imports(supportsAvatars: true)
            let service = imports.resources
            let session = try await service.create(request.uploadDeclaration(), actor: f.user, device: f.device)
            let media = try #require(request.mediaID.uuidValue)
            _ = try await service.previews(.init(session: session, slot: .thumbnail, bytes: images.thumbnailJPEG),
                actor: f.user, device: f.device)
            #expect(try await f.sql.raw("SELECT 1 FROM im.resource_variants WHERE media_id=\(bind: media) AND state='ready'").first() == nil)
            guard case .stored = try await service.previews(.init(session: session, slot: .thumbnail), actor: f.user, device: f.device)
            else { Issue.record("verified but unpublished slot was requested twice"); return }
            if complete {
                _ = try await service.previews(.init(session: session, slot: .poster, bytes: images.posterJPEG),
                    actor: f.user, device: f.device)
            }
            let transport = try #require(imports.transports[f.target.binding])
            try await transport.importBytes(mediaID: request.mediaID, contentType: request.contentType,
                byteCount: request.byteCount, bytes: f.localSource.read(f.old))
            _ = try await service.finalize(.init(locator: session.locator, generation: session.generation), actor: f.user, device: f.device)
            let id = try #require(request.mediaID.uuidValue)
            try await f.sql.raw("UPDATE im.media_scan_outbox SET created_at=TIMESTAMPTZ '1899-01-01' WHERE media_id=\(bind: id)").run()
            let scanner = PlacementMediaScanner(database: f.database, registry: f.registry, scanner: AcceptingReviewScanner(),
                variants: .init(database: f.database, registry: f.registry))
            let worker = try MediaScanWorker(store: PostgresMediaScanStore(database: f.database), provider: scanner)
            #expect(try await worker.runOnce(limit: 1).completedCount == 1)
            let state = try await service.status(session.locator, actor: f.user, device: f.device)
            #expect(state.resourceState == (complete ? .ready : .rejected))
            let rows = try await f.sql.raw("""
                SELECT recipe,size,state,byte_count AS bytes,sha256
                FROM im.resource_variants WHERE media_id=\(bind: id) AND state='ready' ORDER BY size
                """).all(decoding: ReviewVariant.self)
            #expect(rows.map(\.size) == (complete ? [128, 256] : []))
            #expect(rows.allSatisfy { $0.recipe == "avatar" && $0.state == "ready" })
        }
    }

    @Test("chat image uploads publish only the supplied previews and never measure the original",
          .enabled(if: ProcessInfo.processInfo.environment["IM_RESOURCE_TEST_DATABASE_URL"] != nil),
          arguments: ["provided", "missing", "late", "cancel"])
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
            if provided && mode != "late" {
                await #expect(throws: ResourceValidationError.invalidUploadRequest) {
                    _ = try await service.create(request, actor: f.user, device: f.device)
                }
                guard case .supply = try await service.previews(.init(session: session, slot: .thumbnail), actor: f.user, device: f.device)
                else { Issue.record("missing local preview target"); return }
                await #expect(throws: ResourceProviderError.integrityMismatch) {
                    _ = try await service.previews(.init(session: session, slot: .thumbnail, bytes: poster), actor: f.user, device: f.device)
                }
                for slot in ResourcePreviewSlot.allCases {
                    guard case .stored = try await service.previews(.init(session: session, slot: slot, bytes: previews[slot]),
                        actor: f.user, device: f.device) else { Issue.record("missing preview receipt"); return }
                    guard case .stored = try await service.previews(.init(session: session, slot: slot),
                        actor: f.user, device: f.device) else { Issue.record("slot requested twice"); return }
                }
            }
            let replay = try await service.create(declaration, actor: f.user, device: f.device)
            #expect(replay.locator == session.locator)
            if mode == "cancel" {
                _ = try await service.cancel(.init(locator: session.locator, generation: session.generation), actor: f.user, device: f.device)
                await #expect(throws: ResourceProviderError.preconditionFailed) {
                    _ = try await service.previews(.init(session: session, slot: .poster, bytes: poster), actor: f.user, device: f.device)
                }
            } else {
                let transport = try #require(imports.transports[f.target.binding])
                try await transport.importBytes(mediaID: request.mediaID, contentType: request.contentType, byteCount: request.byteCount,
                    bytes: f.localSource.read(f.old))
                _ = try await service.finalize(.init(locator: session.locator, generation: session.generation), actor: f.user, device: f.device)
                let variants = ResourceVariantProcessor(database: f.database, registry: f.registry)
                let scanner = PlacementMediaScanner(database: f.database, registry: f.registry, scanner: AcceptingReviewScanner(), variants: variants)
                try await f.sql.raw("UPDATE im.media_scan_outbox SET created_at=TIMESTAMPTZ '1899-01-01' WHERE media_id=\(bind: id)").run()
                let worker = try MediaScanWorker(store: PostgresMediaScanStore(database: f.database), provider: scanner)
                #expect(try await worker.runOnce(limit: 1).completedCount == 1)
                #expect(try await f.sql.raw("SELECT 1 FROM im.media_objects WHERE media_id=\(bind: id) AND state='available'").first() != nil)
                let delivery = try SignedResourceDelivery(registry: f.registry, baseURL: #require(URL(string: "https://resources.example")),
                    keyID: "test", keys: ["test": Data(repeating: 3, count: 32)])
                let provider = try BoundMediaProvider(database: f.database, registry: f.registry, delivery: delivery, transports: [transport])
                let expiry = Date().addingTimeInterval(60)
                let plan = try await provider.issueDownloadTarget(mediaID: request.mediaID, expiresAt: expiry)
                let manifest = try #require(plan.blockManifest)
                #expect(manifest.blockChecksums == [request.checksum])
                #expect(manifest.byteCount == request.byteCount)
                let range = try ResourceReadRange(byteRange: .init(lowerBound: 0, upperBound: request.byteCount - 1),
                    requestGeneration: UUID(), manifestDigest: manifest.digest, actor: f.user, device: f.device,
                    media: request.mediaID, message: nil)
                let delegated = try await provider.issueDownloadTarget(mediaID: request.mediaID, expiresAt: expiry, range: range)
                #expect(range.matches(delegated))
                if mode == "late" {
                    for slot in ResourcePreviewSlot.allCases {
                        guard case .stored = try await service.previews(.init(session: session, slot: slot, bytes: previews[slot]),
                            actor: f.user, device: f.device) else { Issue.record("late preview failed"); return }
                    }
                }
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

    @Test("direct preview recovery verifies lost responses and replaces only a damaged immutable destination",
          .enabled(if: ProcessInfo.processInfo.environment["IM_RESOURCE_TEST_DATABASE_URL"] != nil))
    func previewRecovery() async throws {
        let previews = try reviewJPEGPreviews()
        try await withFixture(bytes: previews.posterJPEG) { f in
            let imports = try await f.imports()
            let registry = try ResourceStorageRegistry(storages: [DirectPreviewFixture(storage: f.target)],
                defaultBinding: f.target.binding)
            let service = try ResourceService(resolve: imports.resolve, registry: registry,
                transports: Array(imports.transports.values), maximumBytes: 1_000_000,
                allocate: { _ in try f.target.allocate() })
            let request = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
                usage: .messageAttachment(f.room), contentType: "image/jpeg", byteCount: Int64(f.bytes.count),
                checksum: .init(sha256WireBytes: f.digest), clientImageDimensions: previews.posterDimensions,
                clientPreviews: previews)
            let session = try await service.create(request.uploadDeclaration(), actor: f.user, device: f.device)
            func submit(_ slot: ResourcePreviewSlot, confirm: Bool = false) async throws -> ResourcePreviewTargets {
                try await service.previews(.init(session: session, slot: slot, confirm: confirm), actor: f.user, device: f.device)
            }
            func target(_ slot: ResourcePreviewSlot) async throws -> StoredObjectReference {
                guard case .direct(let plan) = try await submit(slot),
                      let id = UUID(uuidString: plan.url.lastPathComponent)
                else { throw ResourceProviderError.configurationInvalid }
                #expect(plan.checksum == request.previewManifest?[slot].checksum)
                return try f.target.allocate(placementID: id)
            }
            func put(_ bytes: Data, _ reference: StoredObjectReference) async throws {
                let file = f.root.appendingPathComponent(UUID().uuidString)
                try bytes.write(to: file)
                _ = try await f.target.write(reference, byteCount: Int64(bytes.count),
                    sha256: Data(SHA256.hash(data: bytes)), bytes: LocalResourceStorage.stream(file: file))
            }
            let thumbnail = try await target(.thumbnail)
            try await put(previews.thumbnailJPEG, thumbnail)
            // Drop the PUT response before confirming. The next query must not request a second PUT.
            guard case .stored = try await submit(.thumbnail) else { Issue.record("lost PUT was not reconciled"); return }
            let broken = try await target(.poster)
            var wrongBytes = previews.posterJPEG
            wrongBytes[wrongBytes.count / 2] ^= 1
            try await put(wrongBytes, broken)
            await #expect(throws: ResourceProviderError.temporarilyUnavailable) {
                try await submit(.poster, confirm: true)
            }
            guard case .stored = try await submit(.thumbnail) else { Issue.record("sibling was lost"); return }
            let replacement = try await target(.poster)
            #expect(replacement != broken && replacement != thumbnail)
            await #expect(throws: ResourceProviderError.preconditionFailed) { try await put(previews.posterJPEG, broken) }
            try await put(previews.posterJPEG, replacement)
            guard case .stored = try await submit(.poster, confirm: true) else { Issue.record("poster was not verified"); return }
            for slot in ResourcePreviewSlot.allCases {
                guard case .stored = try await submit(slot) else { Issue.record("verified slot was requested again"); return }
            }
        }
    }

    @Test("chat images honor deployment-specific size limits independently of avatar processing",
          .enabled(if: ProcessInfo.processInfo.environment["IM_RESOURCE_TEST_DATABASE_URL"] != nil))
    func imagePolicy() async throws {
        try await withFixture { f in
            let imports = try await f.imports()
            let limit: Int64 = 32 * 1_024 * 1_024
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

            let normal = try ResourceService(resolve: imports.resolve, registry: f.registry,
                transports: Array(imports.transports.values), maximumBytes: limit * 2,
                allocate: { _ in try f.target.allocate() })
            let accepted = try await normal.create(request, actor: f.user, device: f.device)
            #expect(accepted.state == .created)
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

private struct ReviewVariant: Decodable { let recipe: String; let size: Int; let state: String; let bytes: Int64; let sha256: Data }
private struct AcceptingReviewScanner: ResourceScanner {
    func scan(_ input: StoredObjectFacts, storage: any ObjectStorage) async throws -> ResourceScanReceipt {
        try .init(input: input, policyVersion: "review-policy", engineVersion: "review-engine", result: .passed)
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
                // Both fixture databases contain retry jobs. A lease may expire or a retry
                // may become eligible between snapshots without creating new work.
                func pendingScans(_ value: DurableWorkMetricsSnapshot) -> Int {
                    value.readyMediaScans + value.scheduledMediaScans + value.leasedMediaScans + value.pausedMediaScans
                }
                func pendingPurges(_ value: DurableWorkMetricsSnapshot) -> Int {
                    value.readyMediaPurges + value.scheduledMediaPurges + value.leasedMediaPurges + value.pausedMediaPurges
                }
                #expect(queued.readyMediaScans >= before.readyMediaScans + 1)
                #expect(pendingScans(queued) == pendingScans(before) + 1)
                #expect(queued.oldestUnfinishedMediaScanAgeSeconds > 86_400)
                #expect(renderPrometheusDurableWorkMetrics(queued).contains(
                    "im_media_scan_oldest_unfinished_age_seconds \(queued.oldestUnfinishedMediaScanAgeSeconds)"))
                let worker = try stores[1].scanWorker(registry: f.registry, scanner: AcceptingReviewScanner(),
                    mediaProbe: nil)
                #expect(try await worker.runOnce(limit: 1).completedCount == 1)
                #expect(try await f.sql.raw("""
                    SELECT 1 FROM im.media_objects m JOIN im.media_scan_outbox q USING(media_id)
                    WHERE m.media_id=\(bind: f.media.uuidValue!) AND m.state='available' AND q.state='completed'
                    """).first() != nil)
                let drained = await metrics.durableWorkMetricsSnapshot()
                #expect(drained.isAvailable)
                // A claim can also close terminal rows left by other jobs. The
                // new job must have left the queue and neither store may gain work.
                #expect(pendingScans(drained) <= pendingScans(before))
                #expect(pendingPurges(drained) == pendingPurges(before))
            }
        }
    }
}


/// Minimal baseline JPEG. Each 8x8 grayscale block is DC 0 followed by EOB.
func avatarTestPreviews() throws -> ResourceClientPreviews {
    func image(_ side: Int) -> Data {
        var data = Data([0xff, 0xd8, 0xff, 0xdb, 0, 67, 0])
        data.append(Data(repeating: 1, count: 64))
        let length = [UInt8(side >> 8), UInt8(side & 255)]
        data.append(contentsOf: [0xff, 0xc0, 0, 11, 8] + length + length + [1, 1, 0x11, 0])
        for table: UInt8 in [0, 16] {
            data.append(contentsOf: [0xff, 0xc4, 0, 20, table, 1])
            data.append(Data(repeating: 0, count: 16))
        }
        data.append(contentsOf: [0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0])
        data.append(Data(repeating: 0, count: side * side / 256))
        data.append(contentsOf: [0xff, 0xd9])
        return data
    }
    return try .init(thumbnailJPEG: image(128), posterJPEG: image(256))
}

private struct DirectPreviewFixture: ObjectStorage, DirectPreviewUploading {
    let storage: LocalResourceStorage
    var binding: StorageBinding { storage.binding }
    func inspect(_ ref: StoredObjectReference) async throws -> StoredObjectFacts { try await storage.inspect(ref) }
    func read(_ ref: StoredObjectReference) async throws -> ResourceByteStream { try await storage.read(ref) }
    func delete(_ ref: StoredObjectReference) async throws { try await storage.delete(ref) }
    func write(_ ref: StoredObjectReference, byteCount: Int64, sha256: Data,
               bytes: ResourceByteStream) async throws -> StoredObjectFacts {
        try await storage.write(ref, byteCount: byteCount, sha256: sha256, bytes: bytes)
    }
    func previewPlan(_ reference: StoredObjectReference, part: ResourcePreviewManifest.Part,
                     expiresAt: Date) async throws -> ResourceTransferPlan {
        let url = try #require(URL(string: "https://preview.invalid/")).appendingPathComponent(reference.placementID.uuidString)
        return try .init(mode: .httpPut, url: url, expiresAt: expiresAt, expectedByteCount: part.byteCount, checksum: part.checksum)
    }
}
