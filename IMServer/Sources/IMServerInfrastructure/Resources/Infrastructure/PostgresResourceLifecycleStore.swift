import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// Every mutation runs the owner's authorization/fence check in the same SQL transaction.
public typealias ResourceTransactionAuthorization = @Sendable (any Database) async throws -> Void

public struct PersistedResourceUpload: Sendable {
    public let sessionID: UUID
    public let mediaID: UUID
    public let generation: Int64
    public let state: String
    public let mediaState: String
    public let requestJSON: String
    public let placement: StoredObjectReference
    public let expiresAt: Date
    public let claimToken: UUID?
}

public struct PostgresResourceLifecycleStore: Sendable {
    package let database: any Database
    package let authorize: ResourceTransactionAuthorization
    public let authorizationExpiresAt: Date?
    public let backgroundDelegationExpiresAt: Date?
    public init(database: any Database, authorizationExpiresAt: Date? = nil, backgroundDelegationExpiresAt: Date? = nil, authorize: @escaping ResourceTransactionAuthorization) {
        self.database = database; self.authorize = authorize; self.authorizationExpiresAt = authorizationExpiresAt; self.backgroundDelegationExpiresAt = backgroundDelegationExpiresAt
    }
    public func create(homeKind: String, homeID: UUID, usageKind: String, actor: UUID, device: UUID, operation: UUID,
                       mediaID: UUID, contentType: String, byteCount: Int64, requestJSON: String,
                       allocate: @escaping @Sendable () throws -> StoredObjectReference,
                       expiresAt: Date, now: Date, displayName: ResourceDisplayName? = nil) async throws -> PersistedResourceUpload {
        let name = try displayName ?? ResourceDisplayName("附件")
        return try await database.transaction { transaction in
            try await authorize(transaction)
            guard let sql = transaction as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
            let key = "resource-upload:\(homeKind):\(homeID):\(actor)"
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: key), 0))").run()
            if let row = try await sql.raw("""
                SELECT s.session_id,s.media_id,s.device_id,s.generation,s.state,s.expires_at,s.claim_token,s.lease_expires_at,
                    s.request_json::text AS request_text, s.placement_json::text AS placement_text, m.state AS media_state
                FROM im.resource_upload_sessions s JOIN im.media_objects m ON m.media_id = s.media_id
                WHERE s.home_kind = \(bind: homeKind) AND s.home_id = \(bind: homeID)
                  AND s.actor_user_id = \(bind: actor) AND s.operation_id = \(bind: operation)
                """).first(decoding: ResourceUploadRow.self) {
                guard row.deviceID == device, row.mediaID == mediaID,
                      try JSONSerialization.jsonObject(with: Data(row.requestText.utf8)) as? NSDictionary == JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? NSDictionary
                else { throw MediaStoreError.idempotencyConflict }
                return try row.value()
            }
            guard postgresTimestampPrecedes(now, expiresAt) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            // Admission and allocation apply only to a new operation. A replay must
            // keep its persisted binding even if the new default has different limits.
            // This closure is pure configuration/identity work, never provider I/O.
            let placement = try allocate()
            let referenceJSON = String(decoding: try ServerJSON.encode(placement), as: UTF8.self)
            // A bounded staging reservation serialized by home + actor. Terminal rows release it.
            guard let quota = try await sql.raw("""
                SELECT COUNT(*)::bigint AS count, COALESCE(SUM(m.byte_count),0)::bigint AS bytes
                FROM im.resource_upload_sessions s JOIN im.media_objects m ON m.media_id=s.media_id
                WHERE s.home_kind=\(bind: homeKind) AND s.home_id=\(bind: homeID) AND s.actor_user_id=\(bind: actor)
                  AND s.state IN ('created','uploading','finalizing')
                """).first(decoding: ResourceReservationRow.self), quota.count < 8,
                  byteCount > 0, byteCount <= 256 * 1_024 * 1_024 - quota.bytes
            else { throw ResourceProviderError.throttled(retryAfter: 30) }
            let session = UUID()
            try await sql.raw("""
                INSERT INTO im.media_objects(media_id,owner_user_id,content_type,byte_count,state,upload_session_id,expires_at,state_updated_at,created_at)
                VALUES(\(bind: mediaID),\(bind: actor),\(bind: contentType),\(bind: byteCount),'pending_upload',\(bind: session),\(bind: expiresAt),\(bind: now),\(bind: now))
                """).run()
            try await sql.raw("""
                INSERT INTO im.resource_catalog(media_id,home_kind,home_id,usage_kind,generation,created_at,display_name)
                VALUES(\(bind:mediaID),\(bind:homeKind),\(bind:homeID),\(bind:usageKind),1,\(bind:now),
                    \(bind: name.value))
                """).run()
            try await sql.raw("""
                INSERT INTO im.resource_upload_sessions(session_id,media_id,home_kind,home_id,actor_user_id,device_id,operation_id,request_json,storage_binding_id,storage_configuration_revision,placement_json,expires_at,created_at,updated_at)
                VALUES(\(bind: session),\(bind: mediaID),\(bind: homeKind),\(bind: homeID),\(bind: actor),\(bind: device),\(bind: operation),\(bind: requestJSON)::jsonb,\(bind: placement.binding.id),\(bind: placement.binding.configurationRevision),\(bind: referenceJSON)::jsonb,\(bind: expiresAt),\(bind: now),\(bind: now))
                """).run()
            return try await load(session: session, actor: actor, device: device, on: transaction, lock: false).value()
        }
    }
    public func uploadUsage(session: UUID, actor: UUID, device: UUID) async throws -> ResourceUsage {
        try await database.transaction { transaction in
            try await authorize(transaction)
            guard let sql = transaction as? any SQLDatabase,
                  let row = try await sql.raw("""
                    SELECT c.usage_kind AS usage, c.home_id AS home
                    FROM im.resource_upload_sessions s JOIN im.resource_catalog c USING(media_id)
                    WHERE s.session_id=\(bind: session) AND s.actor_user_id=\(bind: actor) AND s.device_id=\(bind: device)
                      AND s.home_id=c.home_id AND s.home_kind=c.home_kind
                    """).first(decoding: UploadUsageRow.self)
            else { throw MediaStoreError.uploadNotAuthorized }
            switch row.usage {
            case "user_avatar" where row.home == actor: return .userAvatar
            case "group_avatar": return .groupAvatar(.init(uuid: row.home))
            case "message_attachment": return .messageAttachment(.init(uuid: row.home))
            default: throw MediaStoreError.uploadNotAuthorized
            }
        }
    }

    public func status(session: UUID, actor: UUID, device: UUID) async throws -> PersistedResourceUpload {
        try await database.transaction { transaction in
            try await authorize(transaction)
            return try await load(session: session, actor: actor, device: device, on: transaction, lock: false).value()
        }
    }
    /// Claim is persisted before storage I/O. Expired leases reuse the same output identity.
    public func claimFinalize(session: UUID, generation: Int64, actor: UUID, device: UUID, now: Date) async throws -> PersistedResourceUpload {
        try await database.transaction { transaction in
            try await authorize(transaction)
            let row = try await load(session: session, actor: actor, device: device, on: transaction, lock: true)
            guard row.generation == generation else { throw ResourceProviderError.preconditionFailed }
            if row.state == "completed" { return try row.value() }
            let currentTime = try PersistenceTimestamp(date: now)
            guard let leaseExpiry = postgresFutureTimestamp(now: now, interval: 60) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            guard row.expiresAt.microseconds > currentTime.microseconds, ["created", "uploading", "finalizing"].contains(row.state),
                  row.claimToken == nil || row.leaseExpiresAt.map({ $0.microseconds <= currentTime.microseconds }) == true
            else { throw ResourceProviderError.preconditionFailed }
            guard let sql = transaction as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
            let token = UUID()
            try await sql.raw("UPDATE im.resource_upload_sessions SET state='finalizing',claim_token=\(bind: token),lease_expires_at=\(bind: leaseExpiry),updated_at=\(bind: now) WHERE session_id=\(bind: session)").run()
            return try row.value(state: "finalizing", claimToken: token)
        }
    }
    public func publish(_ claim: PersistedResourceUpload, facts: StoredObjectFacts, actor: UUID, device: UUID, now: Date) async throws {
        try await publishUploadClaim(sessionID: claim.sessionID, mediaID: claim.mediaID,
            generation: claim.generation, placement: claim.placement, claimToken: claim.claimToken,
            facts: facts, actor: actor, device: device, now: now)
    }
    func publishUploadClaim(sessionID: UUID, mediaID: UUID, generation: Int64, placement: StoredObjectReference,
                            claimToken: UUID?, facts: StoredObjectFacts, actor: UUID, device: UUID, now: Date) async throws {
        try await database.transaction { transaction in
            try await authorize(transaction)
            let row = try await load(session: sessionID, actor: actor, device: device, on: transaction, lock: true)
            let currentTime = try PersistenceTimestamp(date: now)
            guard row.state == "finalizing", row.generation == generation, row.claimToken == claimToken,
                  row.expiresAt.microseconds > currentTime.microseconds,
                  row.leaseExpiresAt.map({ $0.microseconds > currentTime.microseconds }) == true, facts.reference == placement,
                  let sql = transaction as? any SQLDatabase else { throw ResourceProviderError.preconditionFailed }
            let reference = String(decoding: try ServerJSON.encode(facts.reference), as: UTF8.self)
            try await sql.raw("""
                INSERT INTO im.resource_blob_placements(placement_id,media_id,generation,reference_json,byte_count,sha256,state,verified_at)
                VALUES(\(bind: facts.reference.placementID),\(bind: mediaID),\(bind: generation),\(bind: reference)::jsonb,\(bind: facts.byteCount),\(bind: facts.sha256),'active',\(bind: now))
                ON CONFLICT(placement_id) DO NOTHING
                """).run()
            if let manifest = facts.blockManifest {
                let data = try ServerJSON.encode(manifest)
                guard try await sql.raw("""
                    UPDATE im.resource_catalog SET block_manifest=\(bind: data)
                    WHERE media_id=\(bind: mediaID) AND generation=\(bind: generation)
                    RETURNING 1
                    """).first() != nil else { throw ResourceProviderError.preconditionFailed }
            }
            try await sql.raw("UPDATE im.media_objects SET state='scanning',state_updated_at=\(bind: now) WHERE media_id=\(bind: mediaID) AND state='pending_upload'").run()
            try await sql.raw("INSERT INTO im.media_scan_outbox(media_id,state,created_at) VALUES(\(bind: mediaID),'pending',\(bind: now)) ON CONFLICT(media_id) DO NOTHING").run()
            try await sql.raw("""
                UPDATE im.resource_upload_sessions SET state='completed',claim_token=NULL,lease_expires_at=NULL,
                    staging_cleanup_pending=true,staging_cleanup_retry_at=\(bind: now),updated_at=\(bind: now)
                WHERE session_id=\(bind: sessionID)
                """).run()
        }
    }
    public func cancel(session: UUID, generation: Int64, actor: UUID, device: UUID, now: Date) async throws -> PersistedResourceUpload {
        try await database.transaction { transaction in
            try await authorize(transaction)
            let row = try await load(session: session, actor: actor, device: device, on: transaction, lock: true)
            let successor = generation.addingReportingOverflow(1)
            guard generation > 0,
                  row.generation == generation || (row.state == "cancelled" && !successor.overflow && row.generation == successor.partialValue)
            else { throw ResourceProviderError.preconditionFailed }
            guard row.state != "completed" else { throw ResourceProviderError.preconditionFailed }
            guard let sql = transaction as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
            if row.state != "cancelled" {
                guard !successor.overflow else { throw ResourceProviderError.preconditionFailed }
                _ = try PersistenceTimestamp(date: now)
                try await sql.raw("UPDATE im.resource_catalog SET generation=generation+1 WHERE media_id=\(bind:row.mediaID)").run()
                try await sql.raw("UPDATE im.resource_upload_sessions SET state='cancelled',generation=generation+1,claim_token=NULL,lease_expires_at=NULL,updated_at=\(bind: now) WHERE session_id=\(bind: session)").run()
                try await sql.raw("UPDATE im.media_objects SET state='expired',state_updated_at=\(bind: now) WHERE media_id=\(bind: row.mediaID)").run()
                try await sql.raw("INSERT INTO im.media_purge_outbox(media_id,reason,state,created_at) VALUES(\(bind: row.mediaID),'unreferenced_expired','pending',\(bind: now)) ON CONFLICT(media_id) DO NOTHING").run()
            }
            return try await load(session: session, actor: actor, device: device, on: transaction, lock: false).value()
        }
    }
    private func load(session: UUID, actor: UUID, device: UUID, on database: any Database, lock: Bool) async throws -> ResourceUploadRow {
        guard let sql = database as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
        let suffix: SQLQueryString = lock ? "FOR UPDATE OF s, m" : ""
        guard let row = try await sql.raw("""
            SELECT s.session_id,s.media_id,s.device_id,s.generation,s.state,s.expires_at,s.claim_token,s.lease_expires_at,
                   s.request_json::text AS request_text,s.placement_json::text AS placement_text,m.state AS media_state
            FROM im.resource_upload_sessions s JOIN im.media_objects m ON m.media_id=s.media_id
            WHERE s.session_id=\(bind: session) AND s.actor_user_id=\(bind: actor) AND s.device_id=\(bind: device)
            \(suffix)
            """).first(decoding: ResourceUploadRow.self) else { throw MediaStoreError.uploadNotAuthorized }
        return row
    }
}
private struct UploadUsageRow: Decodable { let usage: String; let home: UUID }
private struct ResourceReservationRow: Decodable { let count: Int64; let bytes: Int64 }
private struct ResourceUploadRow: Decodable {
    let sessionID: UUID; let mediaID: UUID; let deviceID: UUID; let generation: Int64
    let state: String; let mediaState: String; let requestText: String; let placementText: String; let expiresAt: PersistenceTimestamp
    let claimToken: UUID?; let leaseExpiresAt: PersistenceTimestamp?
    enum CodingKeys: String, CodingKey {
        case sessionID="session_id",mediaID="media_id",deviceID="device_id",generation,state,mediaState="media_state",requestText="request_text",placementText="placement_text",expiresAt="expires_at",claimToken="claim_token",leaseExpiresAt="lease_expires_at"
    }
    func value(state override: String? = nil, claimToken token: UUID? = nil) throws -> PersistedResourceUpload {
        try .init(sessionID: sessionID,mediaID: mediaID,generation: generation,state: override ?? state,mediaState: mediaState,requestJSON: requestText,placement: ServerJSON.decode(StoredObjectReference.self,from: Data(placementText.utf8)),expiresAt: expiresAt.date,claimToken: token ?? claimToken)
    }
}

private struct PreviewSlotRow: Decodable {
    let reference: String
    let state: String
    let bytes: Int64?
    let sha256: Data?
}

extension PostgresResourceLifecycleStore: ResourcePreviewReserving {
    private func withPreviewLock<T: Sendable>(_ row: ResourceUploadSnapshot, actor: UUID, device: UUID,
                                              _ body: @escaping @Sendable (any SQLDatabase) async throws -> T) async throws -> T {
        try await database.transaction { transaction in
            try await authorize(transaction)
            let current = try await load(session: row.sessionID, actor: actor, device: device, on: transaction, lock: true)
            guard current.generation == row.generation, current.mediaID == row.mediaID,
                  (current.mediaState == "pending_upload" && ["created", "uploading"].contains(current.state)) ||
                    (!row.isAvatar && current.state == "completed" && ["scanning", "available"].contains(current.mediaState)),
                  current.expiresAt.date > Date(), let sql = transaction as? any SQLDatabase
            else { throw ResourceProviderError.preconditionFailed }
            return try await body(sql)
        }
    }

    public func reservePreview(_ slot: ResourcePreviewSlot, action: ResourcePreviewReservationAction,
        for row: ResourceUploadSnapshot, actor: UUID, device: UUID,
        allocate: @escaping @Sendable (StorageBinding) throws -> StoredObjectReference) async throws -> ResourcePreviewReservation {
        try await withPreviewLock(row, actor: actor, device: device) { sql in
            guard let part = row.request.previewManifest?[slot] else { throw ResourceProviderError.preconditionFailed }
            let size = slot.size(avatar: row.isAvatar)
            let recipe = row.isAvatar ? "avatar" : "preview"
            let identity: SQLQueryString = """
                media_id=\(bind: row.mediaID) AND generation=\(bind: row.generation)
                AND recipe=\(bind: recipe) AND recipe_version=1 AND size=\(bind: size)
                """
            let existing = try await sql.raw("""
                SELECT reference_json::text AS reference,state,byte_count AS bytes,sha256
                FROM im.resource_variants WHERE \(identity) FOR UPDATE
                """).first(decoding: PreviewSlotRow.self)
            let binding = row.placement.binding
            if let existing {
                let reference = try ServerJSON.decode(StoredObjectReference.self, from: Data(existing.reference.utf8))
                guard reference.binding == binding, reference.placementID != row.placement.placementID
                else { throw ResourceProviderError.configurationInvalid }
                switch (action, existing.state) {
                case (.acquire, "ready"), (.acquire, "verified"):
                    guard existing.bytes == part.byteCount, try existing.sha256 == part.checksum.sha256WireBytes()
                    else { throw ResourceProviderError.integrityMismatch }
                    return .stored
                case (.acquire, "pending"): return .pending(reference)
                case (.acquire, "replacing"): return .replacing(reference)
                case (.invalidate(let old), "pending") where reference == old:
                    try await sql.raw("UPDATE im.resource_variants SET state='replacing' WHERE \(identity)").run()
                    return .replacing(reference)
                case (.replaceFenced(let old), "replacing") where reference == old:
                    break
                default: throw ResourceProviderError.preconditionFailed
                }
            } else if case .acquire = action {
                // This slot has not previously issued an upload target.
            } else { throw ResourceProviderError.preconditionFailed }

            let reference = try allocate(binding)
            let json = String(decoding: try ServerJSON.encode(reference), as: UTF8.self)
            guard reference.binding == binding, reference.placementID != row.placement.placementID,
                  try await sql.raw("""
                    SELECT 1 FROM im.resource_variants WHERE media_id=\(bind: row.mediaID)
                    AND reference_json->>'placementID'=\(bind: reference.placementID.uuidString)
                    """).first() == nil else { throw ResourceProviderError.configurationInvalid }
            if existing != nil {
                try await sql.raw("""
                    UPDATE im.resource_variants SET state='pending',reference_json=\(bind: json)::jsonb,
                        byte_count=NULL,sha256=NULL WHERE \(identity)
                    """).run()
            } else {
                try await sql.raw("""
                    INSERT INTO im.resource_variants(media_id,generation,recipe,size,reference_json,created_at)
                    VALUES(\(bind: row.mediaID),\(bind: row.generation),\(bind: recipe),\(bind: size),\(bind: json)::jsonb,clock_timestamp())
                    """).run()
            }
            return .vacant(reference)
        }
    }

    public func publishImportedPreviews(_ copies: [Int: StoredObjectFacts], for row: ResourceUploadSnapshot,
                                        actor: UUID, device: UUID) async throws {
        try await withPreviewLock(row, actor: actor, device: device) { sql in
            try await ResourceVariantProcessor.publishCopies(sql: sql, mediaID: row.mediaID, generation: row.generation,
                copies: copies, recipe: row.isAvatar ? .avatar : .preview)
        }
    }

    public func reservePreviews(for row: ResourceUploadSnapshot, actor: UUID, device: UUID,
        allocate: @escaping @Sendable (StorageBinding) throws -> StoredObjectReference) async throws -> [Int: StoredObjectReference] {
        guard !row.isAvatar else { throw ResourceProviderError.unsupportedCapability }
        return try await withPreviewLock(row, actor: actor, device: device) { sql in
            try await ResourceVariantProcessor.reserve(sql: sql, mediaID: row.mediaID,
                generation: row.generation, recipe: .preview, sizes: [320, 1280],
                binding: row.placement.binding, allocate: allocate).references
        }
    }
}
