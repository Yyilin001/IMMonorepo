import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// Scans and purges the exact objects registered in the resource catalog.
public struct PlacementMediaScanner: MediaScanProvider {
    let database: any Database
    let registry: ResourceStorageRegistry
    let scanner: any ResourceScanner
    let variants: ResourceVariantProcessor?
    let mediaProbe: (any ResourceMediaProbing)?
    public init(database: any Database, registry: ResourceStorageRegistry, scanner: any ResourceScanner, variants: ResourceVariantProcessor? = nil, mediaProbe: (any ResourceMediaProbing)? = nil) {
        self.database = database; self.registry = registry; self.scanner = scanner; self.variants = variants; self.mediaProbe = mediaProbe
    }
    public func scan(mediaID: MediaID) async throws -> MediaScanResult {
        guard let sql = database as? any SQLDatabase, let id = UUID(uuidString: mediaID.rawValue) else { throw ResourceProviderError.configurationInvalid }
        if let row = try await sql.raw("""
            SELECT p.reference_json::text AS reference,p.byte_count,p.sha256,c.generation,m.content_type,u.request_json::text AS upload_request,
                   EXISTS(SELECT 1 FROM im.resource_forward_outputs o WHERE o.target_media_id=m.media_id) AS forwarded
            FROM im.resource_blob_placements p JOIN im.resource_catalog c ON c.media_id=p.media_id AND c.generation=p.generation
            JOIN im.media_objects m ON m.media_id=c.media_id
            LEFT JOIN im.resource_upload_sessions u ON u.media_id=c.media_id
            WHERE p.media_id=\(bind:id) AND p.state='active'
            """).first(decoding: PlacementRow.self) {
            let facts = try row.facts()
            let receipt = try await scanner.scan(facts, storage: registry.storage(for: facts.reference.binding))
            guard receipt.input == facts else { throw ResourceProviderError.integrityMismatch }
            if receipt.result == .passed, !row.forwarded, row.contentType.hasPrefix("audio/") || row.contentType.hasPrefix("video/") {
                let isVideo = row.contentType.hasPrefix("video/")
                let durationToPersist: Int64?
                let widthToPersist: Int?
                let heightToPersist: Int?
                if let request = row.uploadRequest {
                    // Direct uploads carry a bounded display duration. Missing
                    // metadata does not trigger a second download or a probe.
                    guard let declaration = try? ServerJSON.decode(ResourceUploadRequest.self, from: Data(request.utf8)),
                          declaration.contentType == row.contentType, declaration.mediaID == mediaID else { return .failed }
                    durationToPersist = declaration.clientDurationMilliseconds
                    widthToPersist = nil
                    heightToPersist = nil
                } else {
                    guard let mediaProbe else { throw ResourceProviderError.configurationInvalid }
                    do {
                        let metadata = try await mediaProbe.probe(facts, contentType: row.contentType, storage: registry.storage(for: facts.reference.binding))
                        guard metadata.kind == (isVideo ? .video : .audio) else { throw ResourceProviderError.integrityMismatch }
                        durationToPersist = metadata.durationMilliseconds
                        widthToPersist = metadata.dimensions?.width
                        heightToPersist = metadata.dimensions?.height
                    } catch ResourceTransformError.contentRejected { return .failed }
                }
                try await database.transaction { transaction in
                    guard let owner = transaction as? any SQLDatabase,
                          try await owner.raw("""
                            SELECT 1 FROM im.media_objects m
                            JOIN im.resource_catalog c ON c.media_id=m.media_id
                            JOIN im.resource_blob_placements p ON p.media_id=c.media_id AND p.generation=c.generation AND p.state='active'
                            WHERE m.media_id=\(bind: id) AND m.state='scanning' AND c.generation=\(bind: row.generation)
                                AND p.byte_count=\(bind: facts.byteCount) AND p.sha256=\(bind: facts.sha256)
                            FOR UPDATE OF m,c
                            """).first() != nil else { throw ResourceProviderError.preconditionFailed }
                    try await owner.raw("""
                        UPDATE im.resource_catalog SET duration_ms=\(bind: durationToPersist),
                            pixel_width=\(bind: widthToPersist),pixel_height=\(bind: heightToPersist)
                        WHERE media_id=\(bind: id) AND generation=\(bind: row.generation)
                        """).run()
                }
            }
            if receipt.result == .passed, let variants {
                do { try await variants.prepare(mediaID: id,input: facts) }
                catch ResourceTransformError.contentRejected { return .failed }
            }
            return receipt.result
        }
        throw ResourceProviderError.notFound
    }
}
public struct PlacementMediaPurger: MediaPurgeProvider {
    let database: any Database
    let registry: ResourceStorageRegistry
    let uploads: any MediaPurgeProvider
    public init(database: any Database, registry: ResourceStorageRegistry, uploads: any MediaPurgeProvider) {
        self.database = database; self.registry = registry; self.uploads = uploads
    }
    public func purge(mediaID: MediaID) async throws {
        guard let sql = database as? any SQLDatabase, let id = UUID(uuidString: mediaID.rawValue) else { throw ResourceProviderError.configurationInvalid }
        if try await sql.raw("SELECT 1 FROM im.resource_catalog WHERE media_id=\(bind: id) AND storage_purged_at IS NOT NULL").first() != nil {
            return
        }
        // Fence new migration admission before collecting object identities. The
        // normal GC path already expires media; direct rejected-copy cleanup also
        // needs the same durable closure, not just a transient row lock.
        try await database.transaction { transaction in
            guard let owner = transaction as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
            _ = try await owner.raw("SELECT 1 FROM im.media_objects WHERE media_id=\(bind: id) FOR UPDATE").first()
            try await owner.raw("""
                UPDATE im.media_objects m SET state='expired',state_updated_at=clock_timestamp()
                WHERE media_id=\(bind: id) AND state<>'expired'
                  AND EXISTS(SELECT 1 FROM im.resource_catalog c WHERE c.media_id=m.media_id)
                """).run()
        }
        // Include unpublished destinations so cancel/crash cleanup also fences late writes.
        let rows = try await sql.raw("""
            SELECT placement_json::text AS reference FROM im.resource_upload_sessions WHERE media_id=\(bind: id)
            UNION SELECT reference_json::text AS reference FROM im.resource_blob_placements WHERE media_id=\(bind: id) AND state<>'deleted'
            UNION SELECT reference_json::text AS reference FROM im.resource_variants WHERE media_id=\(bind: id) AND state<>'deleted'
            UNION SELECT reference_json::text AS reference FROM im.resource_forward_outputs WHERE target_media_id=\(bind:id)
            """).all(decoding: PlacementReferenceRow.self)
        for row in rows {
            let reference = try ServerJSON.decode(StoredObjectReference.self, from: Data(row.reference.utf8))
            try await registry.storage(for: reference.binding).delete(reference)
        }
        try await uploads.purge(mediaID: mediaID)
        try await database.transaction { transaction in
            guard let owner = transaction as? any SQLDatabase else { throw ResourceProviderError.configurationInvalid }
            try await owner.raw("UPDATE im.resource_blob_placements SET state='deleted' WHERE media_id=\(bind: id)").run()
            try await owner.raw("UPDATE im.resource_variants SET state='deleted' WHERE media_id=\(bind: id)").run()
            try await owner.raw("""
                UPDATE im.resource_upload_sessions SET staging_cleanup_pending=false,
                    staging_cleanup_claim_token=NULL,staging_cleanup_lease_expires_at=NULL WHERE media_id=\(bind: id)
                """).run()
            try await owner.raw("UPDATE im.resource_catalog SET storage_purged_at=clock_timestamp() WHERE media_id=\(bind: id)").run()
        }
    }
}
private struct PlacementReferenceRow: Decodable { let reference: String }
private struct PlacementRow: Decodable {
    let reference: String; let byteCount: Int64; let sha256: Data; let generation: Int64; let contentType: String; let uploadRequest: String?; let forwarded: Bool
    enum CodingKeys: String, CodingKey { case reference,forwarded,byteCount="byte_count",sha256,generation,contentType="content_type",uploadRequest="upload_request" }
    func facts() throws -> StoredObjectFacts {
        try .init(reference: ServerJSON.decode(StoredObjectReference.self, from: Data(reference.utf8)), byteCount: byteCount, sha256: sha256)
    }
}
