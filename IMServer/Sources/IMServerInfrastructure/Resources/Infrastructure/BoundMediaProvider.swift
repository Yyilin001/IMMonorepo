import IMServerContracts
import IMServerApplication
import FluentKit
import Foundation
import IMCore
import SQLKit

/// Resolves already-authorized downloads through the unified resource catalog.
public struct BoundMediaProvider: MediaObjectProvider, MediaPurgeProvider, MediaImagePreviewProviding, FavoritePreviewProviding {
    private let database: any Database
    private let registry: ResourceStorageRegistry
    private let now: @Sendable () -> Date
    private let delivery: any ResourceDelivery
    private let transports: [StorageBinding: any UploadTransport]

    public init(database: any Database, registry: ResourceStorageRegistry,
                delivery: any ResourceDelivery, transports: [any UploadTransport], now: @escaping @Sendable () -> Date = Date.init) throws {
        var indexed: [StorageBinding: any UploadTransport] = [:]
        for transport in transports {
            guard indexed.updateValue(transport, forKey: transport.binding) == nil
            else { throw ResourceProviderError.configurationInvalid }
        }
        self.database = database; self.registry = registry; self.delivery = delivery
        self.transports = indexed; self.now = now
    }

    public func issueDownloadTarget(mediaID: MediaID, expiresAt: Date) async throws -> ResourceTransferPlan {
        try await issueDownloadTarget(mediaID: mediaID, expiresAt: expiresAt, range: nil)
    }

    public func issueDownloadTarget(mediaID: MediaID, expiresAt: Date,
                                    range: ResourceReadRange?) async throws -> ResourceTransferPlan {
        let sql = try sqlDatabase()
        guard let id = mediaID.uuidValue else { throw ResourceProviderError.configurationInvalid }
        guard let row = try await sql.raw("""
            SELECT p.reference_json::text AS reference,p.byte_count,p.sha256,resource.block_manifest
            FROM im.resource_blob_placements p
            JOIN im.resource_catalog resource ON resource.media_id=p.media_id AND resource.generation=p.generation
            JOIN im.media_objects m ON m.media_id=p.media_id
            WHERE p.media_id=\(bind: id) AND p.state='active' AND m.state='available'
            """).first(decoding: BoundPlacementRow.self)
        else { throw ResourceProviderError.notFound }
        let reference = try ServerJSON.decode(StoredObjectReference.self, from: Data(row.reference.utf8))
        let storage = try registry.storage(for: reference.binding)
        let supportsRange = storage is any RangeDownloadStorage
        let manifest = try row.manifest.map { try ServerJSON.decode(ResourceBlockManifest.self, from: $0) }
        let facts = try StoredObjectFacts(reference: reference, byteCount: row.byteCount, sha256: row.sha256,
            blockManifest: supportsRange ? manifest : nil)
        if let range {
            guard range.media == mediaID, let manifest = facts.blockManifest,
                  range.manifestDigest == manifest.digest, manifest.containsWholeBlocks(range.byteRange)
            else { throw ResourceProviderError.preconditionFailed }
        }
        let deadline = min(expiresAt, now().addingTimeInterval(120))
        let plan = try await delivery.issue(.init(facts: facts, expiresAt: deadline, range: range))
        try plan.validateDownload(facts: facts, expiresAt: deadline, range: range, now: now())
        return plan
    }

    public func issueImagePreviewTarget(mediaID: MediaID, roomID: RoomID, size: MediaImagePreviewSize, expiresAt: Date) async throws -> MediaDownloadTargetEnvelope {
        try await issueImagePreviewTarget(mediaID: mediaID, home: .room(roomID), size: size, expiresAt: expiresAt)
    }

    public func issueImagePreviewTarget(mediaID: MediaID, home: ResourceHome, size: MediaImagePreviewSize,
                                        expiresAt: Date) async throws -> MediaDownloadTargetEnvelope {
        guard let id = mediaID.uuidValue else { throw ResourceProviderError.notFound }
        guard let row = try await sqlDatabase().raw("""
            SELECT v.reference_json::text AS reference,v.byte_count,v.sha256,v.variant_id,v.recipe_version
            FROM im.resource_variants v
            JOIN im.resource_catalog c ON c.media_id=v.media_id AND c.generation=v.generation
            JOIN im.media_objects m ON m.media_id=v.media_id
            WHERE v.media_id=\(bind: id) AND v.recipe='preview' AND v.recipe_version=1
              AND v.size=\(bind: size.rawValue) AND v.state='ready' AND m.state='available'
              AND v.byte_count > 0 AND v.byte_count <= 2097152
            """).first(decoding: BoundPreviewRow.self) else { throw ResourceProviderError.notFound }
        let reference = try ServerJSON.decode(StoredObjectReference.self, from: Data(row.reference.utf8))
        _ = try registry.storage(for: reference.binding)
        let facts = try StoredObjectFacts(reference: reference, byteCount: row.byteCount, sha256: row.sha256)
        let deadline = min(expiresAt, now().addingTimeInterval(120))
        let plan = try await delivery.issue(.init(facts: facts, expiresAt: deadline))
        try plan.validateDownload(facts: facts, expiresAt: deadline, now: now())
        let variant = try ResourceVariantDescriptor(key: .init(resource: .init(home: home, mediaID: mediaID),
            rendition: .derived(id: .init(uuid: row.variantID), version: .init(row.recipeVersion))),
            checksum: .init(value: row.sha256.map { String(format: "%02x", $0) }.joined()), byteCount: row.byteCount)
        return try .init(plan: plan, preview: variant)
    }

    /// Exact immutable placements are deleted by PlacementMediaPurger first.
    /// This operation removes/fences the upload transport's original staging bytes.
    public func purge(mediaID: MediaID) async throws {
        guard let binding = try await binding(mediaID) else { return }
        guard let transport = transports[binding] else { throw ResourceProviderError.configurationInvalid }
        if let multipart = transport as? any MultipartUploadTransport, let id = mediaID.uuidValue,
           let row = try await sqlDatabase().raw("SELECT request_json::text AS request FROM im.resource_upload_sessions WHERE media_id=\(bind: id)").first(decoding: MultipartPurgeRequest.self) {
            let request = try ServerJSON.decode(ResourceUploadRequest.self, from: Data(row.request.utf8))
            if request.clientModes.contains(.httpPartPut) {
                try await multipart.abortParts(mediaID: mediaID, byteCount: request.byteCount, checksum: request.checksum)
            }
        }
        try await transport.abort(mediaID: mediaID)
    }

    public func verifyReferencedBindings() async throws {
        let sql = try sqlDatabase()
        let sessions = try await sql.raw("""
            SELECT DISTINCT storage_binding_id,storage_configuration_revision
            FROM im.resource_upload_sessions LEFT JOIN im.resource_catalog USING(media_id)
            WHERE storage_purged_at IS NULL
            """)
            .all(decoding: ResourceBindingRow.self)
        for row in sessions {
            let binding = try row.binding
            _ = try registry.storage(for: binding)
            guard transports[binding] != nil else { throw ResourceProviderError.configurationInvalid }
        }
        try await ResourceStorageReadiness.verify(database: database, registry: registry)
    }

    private func sqlDatabase() throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
        return sql
    }
    private func binding(_ mediaID: MediaID) async throws -> StorageBinding? {
        guard let id = mediaID.uuidValue else { throw ResourceProviderError.configurationInvalid }
        return try await sqlDatabase().raw("SELECT storage_binding_id,storage_configuration_revision FROM im.resource_upload_sessions WHERE media_id=\(bind: id)")
            .first(decoding: ResourceBindingRow.self)?.binding
    }
}
private struct ResourceBindingRow: Decodable {
    let id: String; let revision: Int
    var binding: StorageBinding { get throws { try .init(id: id, configurationRevision: revision) } }
    enum CodingKeys: String, CodingKey { case id="storage_binding_id",revision="storage_configuration_revision" }
}
private struct BoundPlacementRow: Decodable {
    let manifest: Data?
    let reference: String; let byteCount: Int64; let sha256: Data
    enum CodingKeys: String, CodingKey { case reference,byteCount="byte_count",sha256,manifest="block_manifest" }
}

private struct MultipartPurgeRequest: Decodable { let request: String }

private struct BoundPreviewRow: Decodable {
    let reference: String; let byteCount: Int64; let sha256: Data; let variantID: UUID; let recipeVersion: Int64
    enum CodingKeys: String, CodingKey { case reference,byteCount="byte_count",sha256,variantID="variant_id",recipeVersion="recipe_version" }
}
