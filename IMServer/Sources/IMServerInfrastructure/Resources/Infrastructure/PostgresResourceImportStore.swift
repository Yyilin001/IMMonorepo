import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// Owns import rows and durable source holds. Each target mutation rechecks authorization in its transaction.
public struct PostgresResourceImportStore: ResourceImportPort {
    let resolve: ResourceStoreResolving
    let sources: ResourceImportSourceResolver
    let resolveConcrete: @Sendable (ResourceHome, ResourceUsage?, UserID, DeviceID) async throws -> PostgresResourceLifecycleStore
    // Recovery owners identify physical databases; room routing uses the shard-indexed source registry.
    let recoveryDatabases: [String: any Database]

    public init(resolve: @escaping @Sendable (ResourceHome, ResourceUsage?, UserID, DeviceID) async throws -> PostgresResourceLifecycleStore,
                sources: ResourceImportSourceResolver, recoveryDatabases: [String: any Database]) {
        self.resolveConcrete = resolve; self.resolve = { home, usage, actor, device in try await resolve(home, usage, actor, device) }
        self.sources = sources; self.recoveryDatabases = recoveryDatabases
    }

    public func create(_ request: ResourceImportRequest, actor: UserID, device: DeviceID) async throws {
        guard actor.uuidValue != nil, device.uuidValue != nil, request.operationID.uuidValue != nil,
              request.targetMediaID.uuidValue != nil, request.source.mediaID.uuidValue != nil
        else { throw ResourceProviderError.preconditionFailed }
        let home = request.targetUsage.home(actorUserID: actor)
        let locator = ResourceImportLocator(home: home, operationID: request.operationID)
        let store = try await resolveConcrete(home, request.targetUsage, actor, device)
        let json = try encode(request), homeJSON = try encode(home)
        try await store.database.transaction { transaction in
            try await store.authorize(transaction)
            guard let sql = transaction as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "resource-import:\(actor.rawValue):\(request.operationID.rawValue)"),0))").run()
            if let prior = try await load(locator, actor: actor, device: device, sql: sql) {
                guard try ServerJSON.decode(ResourceImportRequest.self, from: Data(prior.requestText.utf8)) == request
                else { throw MediaStoreError.idempotencyConflict }
            } else {
                try await sql.raw("""
                    INSERT INTO im.resource_imports(actor_user_id,device_id,operation_id,home_json,request_json,target_media_id,created_at,updated_at)
                    VALUES(\(bind: try actor.requireUUID()),\(bind: try device.requireUUID()),\(bind: try request.operationID.requireUUID()),\(bind: homeJSON)::jsonb,\(bind: json)::jsonb,\(bind: try request.targetMediaID.requireUUID()),clock_timestamp(),clock_timestamp())
                    """).run()
            }
        }
    }

    public func snapshot(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID) async throws -> ResourceImportSnapshot {
        try await readSnapshot(locator, actor: actor, device: device, includeTerminalSession: false)
    }
    public func cancellationSnapshot(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID) async throws -> ResourceImportSnapshot {
        try await readSnapshot(locator, actor: actor, device: device, includeTerminalSession: true)
    }
    private func readSnapshot(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID,
                              includeTerminalSession: Bool) async throws -> ResourceImportSnapshot {
        let (_, row, request) = try await context(locator, actor: actor, device: device)
        guard let state = ResourceImportState(rawValue: row.state) else { throw RoomWriteStoreError.corruptPersistenceState }
        let session: ResourceUploadSession?
        if !includeTerminalSession && (state == .cancelled || state == .failed) { session = nil }
        else { session = try row.sessionText.map { try ServerJSON.decode(ResourceUploadSession.self, from: Data($0.utf8)) } }
        return .init(request: request, session: session, state: state)
    }

    public func acquireSource(_ request: ResourceImportRequest, actor: UserID, device: DeviceID) async throws -> ResourceImportSourceGrant {
        let source = try await sources.authorize(request.source, actor: actor, device: device)
        let facts = try await hold(request, actor: actor, database: source.database)
        var previews: [Int: StoredObjectFacts] = [:]
        var duration: Int64?
        if case .message(_, let media, nil) = request.source, case .messageAttachment = request.targetUsage {
            guard let sql = source.database as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
            let id = try media.requireUUID()
            let metadata = try await sql.raw("""
                SELECT generation,duration_ms AS duration FROM im.resource_catalog WHERE media_id=\(bind: id)
                """).first(decoding: ImportMetadata.self)
            if let metadata {
                duration = metadata.duration
                previews = try await ResourceVariantProcessor.readyPreviews(sql: sql, mediaID: id, generation: metadata.generation)
            }
        }
        return .init(contentType: facts.contentType, facts: facts.facts, displayName: facts.displayName,
                     duration: duration, previews: previews, recheck: source.recheck)
    }

    public func attach(_ session: ResourceUploadSession, locator: ResourceImportLocator, actor: UserID, device: DeviceID) async throws {
        let (store, _, _) = try await context(locator, actor: actor, device: device)
        let sessionJSON = try encode(session)
        try await store.database.transaction { transaction in
            try await store.authorize(transaction)
            guard let sql = transaction as? any SQLDatabase,
                  try await sql.raw("UPDATE im.resource_imports SET session_json=\(bind: sessionJSON)::jsonb,state='copying',updated_at=clock_timestamp() WHERE actor_user_id=\(bind: try actor.requireUUID()) AND operation_id=\(bind: try locator.operationID.requireUUID()) AND state NOT IN ('cancelled','failed') RETURNING operation_id").first() != nil
            else { throw ResourceProviderError.preconditionFailed }
        }
    }

    public func mark(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID, state: ResourceImportState) async throws {
        let (store, _, _) = try await context(locator, actor: actor, device: device)
        try await store.database.transaction { transaction in
            try await store.authorize(transaction)
            guard let sql = transaction as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
            try await sql.raw("UPDATE im.resource_imports SET state=\(bind: state.rawValue),updated_at=clock_timestamp() WHERE actor_user_id=\(bind: try actor.requireUUID()) AND operation_id=\(bind: try locator.operationID.requireUUID()) AND state NOT IN ('cancelled','failed')").run()
        }
    }

    public func releaseSource(_ request: ResourceImportRequest, actor: UserID) async throws {
        let source = try await sources.database(for: request.source)
        try await source.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
            try await lockSourceOperation(request, actor: actor, sql: sql)
            // Closure survives even when cancellation wins before the first hold is inserted.
            // A late acquire must never create fresh retained bytes after cleanup was acknowledged.
            try await sql.raw("""
                INSERT INTO im.resource_import_source_closures(actor_user_id,operation_id,closed_at)
                VALUES(\(bind: try actor.requireUUID()),\(bind: try request.operationID.requireUUID()),clock_timestamp())
                ON CONFLICT DO NOTHING
                """).run()
            try await sql.raw("UPDATE im.resource_import_holds SET released_at=clock_timestamp() WHERE actor_user_id=\(bind: try actor.requireUUID()) AND operation_id=\(bind: try request.operationID.requireUUID()) AND released_at IS NULL").run()
        }
        // Cross-home commits cannot be atomic. A missing acknowledgement keeps cleanup eligible;
        // replaying the source UPDATE after either commit boundary is harmless.
        guard let target = try await targetDatabase(for: request.targetUsage.home(actorUserID: actor)) as? any SQLDatabase else {
            throw ResourceProviderError.configurationInvalid
        }
        guard try await target.raw("""
            UPDATE im.resource_imports SET source_released_at=COALESCE(source_released_at,clock_timestamp())
            WHERE actor_user_id=\(bind: try actor.requireUUID()) AND operation_id=\(bind: try request.operationID.requireUUID())
              AND state IN ('processing','ready','cancelled','failed') RETURNING operation_id
            """).first() != nil else { throw ResourceProviderError.preconditionFailed }
    }

    public func recoveryCandidates(ownerID: String, limit: Int) async throws -> [ResourceImportRecoveryItem] {
        guard (1...100).contains(limit), let sql = recoveryDatabases[ownerID] as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
        let rows = try await sql.raw("""
            SELECT actor_user_id,device_id,request_json::text AS request_text
            FROM im.resource_imports WHERE state IN ('pending','copying','processing') OR source_released_at IS NULL
            ORDER BY updated_at,operation_id LIMIT \(bind: limit)
            """).all(decoding: ImportRecoveryRow.self)
        return try rows.map { row in
            let request = try ServerJSON.decode(ResourceImportRequest.self, from: Data(row.requestText.utf8))
            let actor = UserID(uuid: row.actorUserID), device = DeviceID(uuid: row.deviceID)
            return .init(ownerID: ownerID, request: request, locator: .init(home: request.targetUsage.home(actorUserID: actor), operationID: request.operationID), actor: actor, device: device)
        }
    }

    public func reconcileTargetClosure(_ item: ResourceImportRecoveryItem) async throws -> Bool {
        guard let sql = recoveryDatabases[item.ownerID] as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
        // Trusted recovery only observes uploads this exact import already committed. It never
        // bypasses authorization for admission, source reads, upload, cancellation or client status.
        return try await sql.raw("""
            WITH closure AS (
                SELECT i.actor_user_id,i.operation_id,
                    CASE WHEN i.state IN ('cancelled','failed') THEN i.state
                         WHEN s.state IN ('cancelled','expired','failed') OR m.state IN ('failed','expired') THEN 'failed'
                         WHEN m.state='available' THEN 'ready'
                         ELSE 'processing' END AS state
                FROM im.resource_imports i
                LEFT JOIN im.resource_upload_sessions s ON s.media_id=i.target_media_id
                  AND s.actor_user_id=i.actor_user_id AND s.device_id=i.device_id
                  AND s.operation_id=i.operation_id AND i.session_json IS NOT NULL
                LEFT JOIN im.media_objects m ON m.media_id=s.media_id
                WHERE i.actor_user_id=\(bind: try item.actor.requireUUID()) AND i.device_id=\(bind: try item.device.requireUUID())
                  AND i.operation_id=\(bind: try item.locator.operationID.requireUUID())
                  AND (i.state IN ('ready','cancelled','failed') OR s.state IN ('completed','cancelled','expired','failed'))
                FOR UPDATE OF i
            )
            UPDATE im.resource_imports i SET state=closure.state,updated_at=clock_timestamp()
            FROM closure WHERE i.actor_user_id=closure.actor_user_id AND i.operation_id=closure.operation_id
            RETURNING i.operation_id
            """).first() != nil
    }

    public func recordRecoveryFailure(_ item: ResourceImportRecoveryItem) async throws -> Bool {
        guard let sql = recoveryDatabases[item.ownerID] as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
        let actorID = try item.actor.requireUUID(), operationID = try item.locator.operationID.requireUUID()
        let terminal = try await sql.raw("""
            UPDATE im.resource_imports i SET state='failed',updated_at=clock_timestamp()
            WHERE actor_user_id=\(bind: actorID) AND operation_id=\(bind: operationID)
              AND i.state IN ('pending','copying','processing')
              AND ((i.session_json IS NULL AND i.created_at < clock_timestamp()-interval '24 hours')
                   OR EXISTS (SELECT 1 FROM im.resource_upload_sessions s WHERE s.media_id=i.target_media_id AND s.state IN ('cancelled','expired','failed')))
            RETURNING operation_id
            """).first() != nil
        if !terminal {
            try await sql.raw("UPDATE im.resource_imports SET updated_at=clock_timestamp() WHERE actor_user_id=\(bind: actorID) AND operation_id=\(bind: operationID) AND state IN ('pending','copying','processing')").run()
        }
        return terminal
    }

    private func context(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID) async throws -> (PostgresResourceLifecycleStore, ResourceImportRow, ResourceImportRequest) {
        guard actor.uuidValue != nil, device.uuidValue != nil, locator.operationID.uuidValue != nil else { throw ResourceProviderError.preconditionFailed }
        let lookup = try await resolveConcrete(locator.home, nil, actor, device)
        let row = try await lookup.database.transaction { transaction in
            try await lookup.authorize(transaction)
            guard let sql = transaction as? any SQLDatabase,
                  let row = try await load(locator, actor: actor, device: device, sql: sql)
            else { throw MediaStoreError.uploadNotAuthorized }
            return row
        }
        let request = try ServerJSON.decode(ResourceImportRequest.self, from: Data(row.requestText.utf8))
        guard request.targetUsage.home(actorUserID: actor) == locator.home else { throw MediaStoreError.uploadNotAuthorized }
        return (try await resolveConcrete(locator.home, request.targetUsage, actor, device), row, request)
    }

    private func targetDatabase(for home: ResourceHome) async throws -> any Database {
        switch home {
        case .account: return sources.control
        case .room(let room):
            let route = try await sources.rooms.route(for: room)
            guard let database = sources.owners[route.shardID] else { throw ResourceProviderError.configurationInvalid }
            return database
        }
    }

    private func load(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID, sql: any SQLDatabase) async throws -> ResourceImportRow? {
        try await sql.raw("SELECT request_json::text AS request_text,session_json::text AS session_text,target_media_id,state FROM im.resource_imports WHERE actor_user_id=\(bind: try actor.requireUUID()) AND device_id=\(bind: try device.requireUUID()) AND operation_id=\(bind: try locator.operationID.requireUUID())").first(decoding: ResourceImportRow.self)
    }

    private func hold(_ request: ResourceImportRequest, actor: UserID, database: any Database) async throws -> ImportSourceFacts {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
            try await lockSourceOperation(request, actor: actor, sql: sql)
            guard try await sql.raw("SELECT 1 FROM im.resource_import_source_closures WHERE actor_user_id=\(bind: try actor.requireUUID()) AND operation_id=\(bind: try request.operationID.requireUUID())").first() == nil
            else { throw ResourceProviderError.preconditionFailed }
            guard let media = try await sql.raw("SELECT content_type FROM im.media_objects WHERE media_id=\(bind: try request.source.mediaID.requireUUID()) AND state='available' FOR UPDATE").first(decoding: ImportContentType.self)
            else { throw ResourceProviderError.notFound }
            if let previous = try await heldSource(request, actor: actor, sql: sql) { return previous }
            let variant: ResourceVariantID?
            switch request.source { case .message(_, _, let value): variant = value; case .avatar(_, _, let value): variant = value }
            let query: SQLQueryString
            if let variant {
                guard let variantID = variant.uuidValue else { throw ResourceProviderError.preconditionFailed }
                query = """
                    SELECT v.reference_json::text AS reference,v.byte_count,v.sha256,
                        'image/jpeg' AS variant_type
                    FROM im.resource_variants v JOIN im.resource_catalog c
                      ON c.media_id=v.media_id AND c.generation=v.generation
                    WHERE v.media_id=\(bind: try request.source.mediaID.requireUUID())
                      AND v.variant_id=\(bind: variantID) AND v.state='ready'
                    """
            } else {
                query = """
                    SELECT p.reference_json::text AS reference,p.byte_count,p.sha256
                    FROM im.resource_blob_placements p JOIN im.resource_catalog c
                      ON c.media_id=p.media_id AND c.generation=p.generation
                    WHERE p.media_id=\(bind: try request.source.mediaID.requireUUID()) AND p.state='active'
                    """
            }
            guard let row = try await sql.raw(query).first(decoding: ImportSourceRow.self) else { throw ResourceProviderError.notFound }
            let json = try encode(request)
            try await sql.raw("""
                INSERT INTO im.resource_import_holds(actor_user_id,operation_id,media_id,reference_json,
                    request_json,byte_count,sha256,content_type,created_at)
                VALUES(\(bind: try actor.requireUUID()),\(bind: try request.operationID.requireUUID()),\(bind: try request.source.mediaID.requireUUID()),
                    \(bind: row.reference)::jsonb,\(bind: json)::jsonb,\(bind: row.byteCount),\(bind: row.sha256),
                    \(bind: row.variantType ?? media.contentType),clock_timestamp()) ON CONFLICT DO NOTHING
                """).run()
            guard let held = try await heldSource(request, actor: actor, sql: sql) else { throw ResourceProviderError.preconditionFailed }
            return held
        }
    }

    private func lockSourceOperation(_ request: ResourceImportRequest, actor: UserID, sql: any SQLDatabase) async throws {
        try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "resource-import-source:\(actor.rawValue):\(request.operationID.rawValue)"),0))").run()
    }

    private func heldSource(_ request: ResourceImportRequest, actor: UserID, sql: any SQLDatabase) async throws -> ImportSourceFacts? {
        guard let hold = try await sql.raw("""
            SELECT hold.request_json::text AS request_text,hold.reference_json::text AS reference,
                hold.byte_count,hold.sha256,hold.content_type,hold.released_at,catalog.display_name,
                (SELECT catalog.block_manifest FROM im.resource_blob_placements p WHERE p.media_id=hold.media_id
                 AND p.generation=catalog.generation AND p.reference_json=hold.reference_json AND p.state='active') AS manifest
            FROM im.resource_import_holds hold JOIN im.resource_catalog catalog ON catalog.media_id=hold.media_id
            WHERE hold.actor_user_id=\(bind: try actor.requireUUID()) AND hold.operation_id=\(bind: try request.operationID.requireUUID())
            """).first(decoding: ImportHoldRow.self) else { return nil }
        guard hold.releasedAt == nil,
              try ServerJSON.decode(ResourceImportRequest.self, from: Data(hold.requestText.utf8)) == request
        else { throw MediaStoreError.idempotencyConflict }
        return try .init(contentType: hold.contentType, displayName: .init(hold.displayName), facts: .init(
            reference: ServerJSON.decode(StoredObjectReference.self, from: Data(hold.reference.utf8)),
            byteCount: hold.byteCount, sha256: hold.sha256,
            blockManifest: hold.manifest.map { try ServerJSON.decode(ResourceBlockManifest.self, from: $0) }))
    }

    private func encode<T: Encodable>(_ value: T) throws -> String { String(decoding: try ServerJSON.encode(value), as: UTF8.self) }
}

private struct ResourceImportRow: Decodable {
    let requestText: String; let sessionText: String?; let targetMediaID: UUID; let state: String
    enum CodingKeys: String, CodingKey { case requestText = "request_text", sessionText = "session_text", targetMediaID = "target_media_id", state }
}
private struct ImportContentType: Decodable { let contentType: String; enum CodingKeys: String, CodingKey { case contentType = "content_type" } }
private struct ImportSourceFacts { let contentType: String; let displayName: ResourceDisplayName; let facts: StoredObjectFacts }
private struct ImportSourceRow: Decodable {
    let reference: String; let byteCount: Int64; let sha256: Data; let variantType: String?
    enum CodingKeys: String, CodingKey { case reference, byteCount = "byte_count", sha256, variantType = "variant_type" }
}
private struct ImportHoldRow: Decodable {
    let manifest: Data?
    let requestText: String; let reference: String; let byteCount: Int64; let sha256: Data
    let contentType: String; let displayName: String; let releasedAt: Date?
    enum CodingKeys: String, CodingKey {
        case manifest, requestText = "request_text", reference, byteCount = "byte_count", sha256, contentType = "content_type", releasedAt = "released_at", displayName = "display_name"
    }
}
private struct ImportRecoveryRow: Decodable {
    let actorUserID: UUID; let deviceID: UUID; let requestText: String
    enum CodingKeys: String, CodingKey { case actorUserID = "actor_user_id", deviceID = "device_id", requestText = "request_text" }
}

private struct ImportMetadata: Decodable { let generation: Int64; let duration: Int64? }
