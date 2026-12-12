import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// Bridges the durable forward inbox to exact objects in the resource catalog.
public struct ResourceForwardMediaCopier: ForwardMediaObjectCopying {
    private let sourceDatabases: [String: any Database]
    private let target: PostgresForwardMediaImportStore
    private let registry: ResourceStorageRegistry
    private let allocate: @Sendable (StorageBinding) throws -> StoredObjectReference
    private let maximumBytes: Int64
    private let now: @Sendable () -> Date

    public init(sourceDatabases: [String: any Database], target: PostgresForwardMediaImportStore,
                registry: ResourceStorageRegistry, maximumBytes: Int64,
                allocate: @escaping @Sendable (StorageBinding) throws -> StoredObjectReference,
                now: @escaping @Sendable () -> Date = Date.init) throws {
        guard !sourceDatabases.isEmpty, sourceDatabases.keys.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              maximumBytes > 0 else { throw ResourceProviderError.configurationInvalid }
        self.sourceDatabases = sourceDatabases
        self.target = target
        self.registry = registry
        self.maximumBytes = maximumBytes
        self.allocate = allocate
        self.now = now
    }

    public func copy(_ lease: ForwardMediaImportLease) async throws -> ForwardMediaCopyReceipt {
        guard lease.source.byteCount <= maximumBytes else { throw ForwardMediaCopyError.sizeLimitExceeded }
        guard lease.targetMediaID.uuidValue != lease.source.mediaID else { throw ForwardMediaCopyError.contentConflict }
        try Task.checkCancellation()
        let existing = try await target.resourceCopyOutput(lease, now: now())
        if let existing {
            do {
                let observed = try await registry.storage(for: existing.reference.binding).inspect(existing.reference)
                guard observed == existing else { throw ForwardMediaCopyError.contentConflict }
                return try .init(byteCount: existing.byteCount, digest: existing.sha256)
            } catch ResourceProviderError.notFound {
                // The intent exists but its I/O has not durably completed yet.
            }
        }
        let (source, details) = try await sourceFacts(lease)
        // Placement bytes must match the frozen message attachment, before
        // preparing an output. A known short source is a terminal integrity
        // failure, not a transient destination precondition to retry.
        guard source.byteCount == lease.source.byteCount else { throw ForwardMediaCopyError.byteCountMismatch }
        let output = try await target.prepareResourceCopy(lease, source: source, allocate: {
            let reference = try allocate(registry.defaultBinding)
            guard reference.binding == registry.defaultBinding else { throw ResourceProviderError.configurationInvalid }
            return reference
        }, now: now())
        do {
            // The original is the durable last step. After a lost acknowledgement,
            // finding it proves all independent preview references are already ready.
            let refs = try await target.prepareForwardDetails(lease, details: details, output: output, now: now(), allocate: allocate)
            var copies: [Int: StoredObjectFacts] = [:]
            for (size, preview) in details.previews {
                guard let ref = refs[size], ref != output.reference else { throw ForwardMediaCopyError.contentConflict }
                copies[size] = try await registry.copyVerified(preview, to: ref)
            }
            if !copies.isEmpty { try await target.publishForwardPreviews(lease, copies: copies, now: now()) }
            let copied = try await registry.copyVerified(source, to: output.reference)
            guard copied == output else { throw ForwardMediaCopyError.contentConflict }
            try Task.checkCancellation()
            return try .init(byteCount: copied.byteCount, digest: copied.sha256)
        } catch ResourceProviderError.integrityMismatch { throw ForwardMediaCopyError.contentConflict }
    }

    private func sourceFacts(_ lease: ForwardMediaImportLease) async throws -> (StoredObjectFacts, ForwardResourceDetails) {
        guard let sql = sourceDatabases[lease.export.intent.sourceShardID] as? any SQLDatabase
        else { throw ForwardMediaCopyError.sourceUnavailable }
        // The source export is the durable authorization/hold. Do not reinterpret a
        // committed export using current mutable membership or a user download grant.
        guard try await sql.raw("""
            SELECT 1 FROM im.message_forward_exports e
            WHERE e.export_id=\(bind:lease.export.intent.exportID) AND e.source_shard_id=\(bind:lease.export.intent.sourceShardID)
              AND e.payload_digest=\(bind:lease.export.digest)
              AND NOT EXISTS(SELECT 1 FROM im.message_forward_export_receipts r WHERE r.export_id=e.export_id)
            """).first() != nil else { throw ForwardMediaCopyError.sourceUnavailable }
        guard try await sql.raw("SELECT 1 FROM im.resource_catalog WHERE media_id=\(bind:lease.source.mediaID)").first() != nil
        else { throw ForwardMediaCopyError.sourceUnavailable }
        guard let row = try await sql.raw("""
            SELECT p.reference_json::text AS reference,p.byte_count,p.sha256,c.generation,c.block_manifest,
                   c.duration_ms AS duration,c.pixel_width AS width,c.pixel_height AS height
            FROM im.resource_catalog c
            JOIN im.resource_blob_placements p ON p.media_id=c.media_id AND p.generation=c.generation
            JOIN im.media_objects m ON m.media_id=c.media_id
            WHERE c.media_id=\(bind:lease.source.mediaID) AND c.home_kind='room'
              AND c.home_id=\(bind:lease.export.intent.sourceRoomID) AND c.usage_kind='message_attachment'
              AND p.state='active' AND m.state='available' AND m.upload_session_id=\(bind:lease.source.uploadSessionID)
              AND m.content_type=\(bind:lease.source.contentType) AND m.byte_count=\(bind:lease.source.byteCount)
            """).first(decoding:ForwardSourcePlacement.self) else { throw ForwardMediaCopyError.sourceUnavailable }
        let facts = try StoredObjectFacts(reference: ServerJSON.decode(StoredObjectReference.self, from: Data(row.reference.utf8)),
                                          byteCount: row.byteCount, sha256: row.sha256,
                                          blockManifest: row.manifest.map { try ServerJSON.decode(ResourceBlockManifest.self, from: $0) })
        let previews = try await ResourceVariantProcessor.readyPreviews(sql: sql, mediaID: lease.source.mediaID, generation: row.generation)
        return (facts, .init(duration: row.duration, width: row.width, height: row.height, previews: previews))
    }
}

struct ForwardResourceDetails: Sendable {
    let duration: Int64?
    let width: Int?
    let height: Int?
    let previews: [Int: StoredObjectFacts]
}

private struct ForwardSourcePlacement: Decodable {
    let reference: String
    let byteCount: Int64
    let sha256: Data
    let manifest: Data?
    let generation: Int64
    let duration: Int64?
    let width: Int?
    let height: Int?
    enum CodingKeys: String, CodingKey { case reference, byteCount="byte_count", sha256, generation, manifest="block_manifest", duration, width, height }
}
