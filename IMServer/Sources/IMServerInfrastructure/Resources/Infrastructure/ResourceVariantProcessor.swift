import IMServerContracts
import IMServerApplication
import FluentKit
import Foundation
import IMCore
import SQLKit

public struct ResourceVariantProcessor: Sendable {
    let database:any Database
    let registry:ResourceStorageRegistry
    public init(database: any Database, registry: ResourceStorageRegistry) {
        self.database = database
        self.registry = registry
    }

    public func prepare(mediaID:UUID,input:StoredObjectFacts) async throws {
        guard let sql=database as? any SQLDatabase,
              let session=try await sql.raw("""
                SELECT resource.generation,resource.usage_kind,media.content_type,upload.request_json::text AS upload_request
                FROM im.resource_catalog resource JOIN im.media_objects media USING(media_id)
                LEFT JOIN im.resource_upload_sessions upload ON upload.media_id=resource.media_id
                WHERE resource.media_id=\(bind:mediaID) AND media.state='scanning'
                """).first(decoding:VariantResourceRow.self)
        else { throw ResourceProviderError.preconditionFailed }
        let declaration: ResourceUploadRequest?
        do {
            declaration = try session.uploadRequest.map { try ServerJSON.decode(ResourceUploadRequest.self, from: Data($0.utf8)) }
        } catch { throw ResourceTransformError.contentRejected }
        let avatar = session.usageKind == "user_avatar" || session.usageKind == "group_avatar"
        guard avatar || session.usageKind == "message_attachment" else { throw ResourceProviderError.configurationInvalid }
        guard let declaration, let manifest = declaration.previewManifest, let original = declaration.clientImageDimensions else {
            if avatar { throw ResourceTransformError.contentRejected }
            return
        }
        guard declaration.contentType == session.contentType, declaration.mediaID.uuidValue == mediaID,
              declaration.byteCount == input.byteCount, try declaration.checksum.sha256WireBytes() == input.sha256
        else { throw ResourceTransformError.contentRejected }

        let recipe: ResourceRecipe = avatar ? .avatar : .preview
        let sizes = avatar ? [128, 256] : [320, 1280]
        let rows = try await sql.raw("""
            SELECT size,reference_json::text AS reference,state FROM im.resource_variants
            WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation)
              AND recipe=\(bind: recipe.rawValue) AND recipe_version=1 AND state<>'deleted'
            """).all(decoding: VariantOutputRow.self)
        if avatar && Set(rows.map(\.size)) != Set(sizes) { throw ResourceTransformError.contentRejected }
        guard rows.contains(where: { $0.state != "ready" }) else { return }
        var slots: [Int: StoredObjectReference] = [:]
        for row in rows where avatar || row.state == "pending" {
            guard sizes.contains(row.size) else { throw ResourceProviderError.configurationInvalid }
            let slot = row.size == sizes[0] ? 320 : 1280
            slots[slot] = try ServerJSON.decode(StoredObjectReference.self, from: Data(row.reference.utf8))
        }
        let facts: [Int: StoredObjectFacts]
        do {
            facts = try await ResourcePreviewWriter.verify(manifest, dimensions: original, avatar: avatar,
                outputs: slots, registry: registry)
        } catch ResourceProviderError.integrityMismatch { throw ResourceTransformError.contentRejected }
        guard !facts.isEmpty else { return }
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase,
                  try await sql.raw("""
                    SELECT 1 FROM im.media_objects m JOIN im.resource_catalog c USING(media_id)
                    WHERE m.media_id=\(bind: mediaID) AND m.state='scanning' AND c.generation=\(bind: session.generation)
                    FOR UPDATE OF m,c
                    """).first() != nil else { throw ResourceProviderError.preconditionFailed }
            try await Self.publishCopies(sql: sql, mediaID: mediaID, generation: session.generation,
                copies: facts, recipe: recipe)
        }
    }

    /// The caller holds the media row lock. Persist intents before issuing
    /// capabilities or writing bytes, so purge always sees every destination.
    static func reserve(sql: any SQLDatabase, mediaID: UUID, generation: Int64, recipe: ResourceRecipe,
                        sizes: [Int], binding: StorageBinding,
                        allocate: (@Sendable (StorageBinding) throws -> StoredObjectReference)?) async throws
        -> (references: [Int: StoredObjectReference], ready: Bool) {
        if let allocate {
            for size in sizes {
                let reference = try allocate(binding)
                guard reference.binding == binding else { throw ResourceProviderError.configurationInvalid }
                let json = String(decoding: try ServerJSON.encode(reference), as: UTF8.self)
                try await sql.raw("""
                    INSERT INTO im.resource_variants(variant_id,media_id,generation,recipe,size,reference_json,created_at)
                    VALUES(\(bind: UUID()),\(bind: mediaID),\(bind: generation),\(bind: recipe.rawValue),\(bind: size),\(bind: json)::jsonb,clock_timestamp())
                    ON CONFLICT(media_id,generation,recipe,recipe_version,size) DO NOTHING
                    """).run()
            }
        }
        let rows = try await sql.raw("""
            SELECT size,reference_json::text AS reference,state FROM im.resource_variants
            WHERE media_id=\(bind: mediaID) AND generation=\(bind: generation) AND recipe=\(bind: recipe.rawValue)
              AND recipe_version=1 AND state<>'deleted'
            """).all(decoding: VariantOutputRow.self)
        guard Set(rows.map(\.size)) == Set(sizes) else { throw ResourceTransformError.contentRejected }
        let references = try Dictionary(uniqueKeysWithValues: rows.map {
            ($0.size, try ServerJSON.decode(StoredObjectReference.self, from: Data($0.reference.utf8)))
        })
        return (references, rows.allSatisfy { $0.state == "ready" })
    }


}

private struct VariantResourceRow:Decodable {
    let generation:Int64;let usageKind:String;let contentType:String;let uploadRequest:String?
    enum CodingKeys:String,CodingKey { case generation,usageKind="usage_kind",contentType="content_type",uploadRequest="upload_request" }
}
private struct VariantOutputRow:Decodable { let size:Int;let reference:String;let state:String }

extension ResourceVariantProcessor {
    static func readyPreviews(sql: any SQLDatabase, mediaID: UUID, generation: Int64) async throws -> [Int: StoredObjectFacts] {
        let rows = try await sql.raw("""
            SELECT size,reference_json::text AS reference,byte_count AS bytes,sha256 FROM im.resource_variants
            WHERE media_id=\(bind: mediaID) AND generation=\(bind: generation)
              AND recipe='preview' AND recipe_version=1 AND state='ready' AND size IN (320,1280)
            """).all(decoding: PreviewPlacement.self)
        return try Dictionary(uniqueKeysWithValues: rows.map { variant in
            let reference = try ServerJSON.decode(StoredObjectReference.self, from: Data(variant.reference.utf8))
            return (variant.size, try StoredObjectFacts(reference: reference, byteCount: variant.bytes, sha256: variant.sha256))
        })
    }

    static func publishCopies(sql: any SQLDatabase, mediaID: UUID, generation: Int64,
                              copies: [Int: StoredObjectFacts], recipe: ResourceRecipe = .preview) async throws {
        guard Set(copies.keys).isSubset(of: [320, 1280]) else { throw ResourceProviderError.integrityMismatch }
        let nextState = recipe == .avatar ? "verified" : "ready"
        for (slot, copy) in copies {
            let size = recipe == .avatar ? (slot == 320 ? 128 : 256) : slot
            let encoded = String(decoding: try ServerJSON.encode(copy.reference), as: UTF8.self)
            guard try await sql.raw("""
                UPDATE im.resource_variants SET state=CASE WHEN state='ready' THEN state ELSE \(bind: nextState) END,byte_count=\(bind: copy.byteCount),sha256=\(bind: copy.sha256)
                WHERE media_id=\(bind: mediaID) AND generation=\(bind: generation) AND recipe=\(bind: recipe.rawValue) AND recipe_version=1
                  AND size=\(bind: size) AND reference_json=\(bind: encoded)::jsonb AND state IN ('pending','verified','ready')
                  AND (state='pending' OR (byte_count=\(bind: copy.byteCount) AND sha256=\(bind: copy.sha256)))
                RETURNING 1
                """).first() != nil else { throw ResourceProviderError.preconditionFailed }
        }
        if recipe == .avatar {
            // Keep a single verified slot private. Both rows become visible in
            // the transaction that confirms the second member of this exact pair.
            let pair: SQLQueryString = """
                media_id=\(bind: mediaID) AND generation=\(bind: generation) AND recipe='avatar'
                AND recipe_version=1 AND size IN (128,256) AND state IN ('verified','ready')
                """
            try await sql.raw("""
                UPDATE im.resource_variants SET state='ready' WHERE \(pair)
                  AND (SELECT count(*) FROM im.resource_variants WHERE \(pair))=2
                """).run()
        }
    }
}

private struct PreviewPlacement: Decodable {
    let size: Int
    let reference: String
    let bytes: Int64
    let sha256: Data
}
