import Crypto
import IMServerContracts
import IMServerApplication
import FluentKit
import Foundation
import IMCore
import SQLKit

public struct ResourceVariantProcessor: Sendable {
    let database:any Database
    let registry:ResourceStorageRegistry
    let transformer:(any ResourceTransformer)?
    let allocate:@Sendable (StorageBinding) throws -> StoredObjectReference
    public init(database:any Database,registry:ResourceStorageRegistry,transformer:(any ResourceTransformer)?,
                allocate:@escaping @Sendable (StorageBinding) throws -> StoredObjectReference) {
        self.database=database;self.registry=registry;self.transformer=transformer;self.allocate=allocate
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
        let recipe: ResourceRecipe
        let manifest: ResourcePreviewManifest?
        switch session.usageKind {
        case "user_avatar", "group_avatar":
            recipe = .avatar
            manifest = nil
        case "message_attachment":
            // A forward copies its already admitted previews before publishing the
            // original. Missing previews are allowed and never trigger decoding.
            guard let declaration, let expected = declaration.previewManifest else { return }
            guard declaration.contentType == session.contentType, declaration.mediaID.uuidValue == mediaID,
                  declaration.byteCount == input.byteCount,
                  try declaration.checksum.sha256WireBytes() == input.sha256
            else { throw ResourceTransformError.contentRejected }
            manifest = expected
            recipe = .preview
        default: throw ResourceProviderError.configurationInvalid
        }
        let sizes = recipe == .avatar ? [128, 256] : [320, 1280]
        let reservation = try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase,
                  try await sql.raw("SELECT 1 FROM im.media_objects WHERE media_id=\(bind: mediaID) AND state='scanning' FOR UPDATE").first() != nil
            else { throw ResourceProviderError.preconditionFailed }
            return try await Self.reserve(sql: sql, mediaID: mediaID, generation: session.generation,
                recipe: recipe, sizes: sizes, binding: input.reference.binding, allocate: recipe == .avatar ? allocate : nil)
        }
        if reservation.ready { return }
        let outputs = reservation.references
        let facts: [Int: StoredObjectFacts]
        let dimensions: ResourceImageDimensions?
        if let manifest {
            guard let original = declaration?.clientImageDimensions else { throw ResourceTransformError.contentRejected }
            facts = try await verifyPreviews(manifest, original: original, outputs: outputs)
            dimensions = nil
        } else {
            guard let transformer else { throw ResourceProviderError.unsupportedCapability }
            let receipts = try await transformer.transform(input: input, recipe: recipe, outputs: outputs, registry: registry)
            guard Set(receipts.map(\.size)) == Set(sizes), receipts.count == sizes.count,
                  let measured = receipts.first?.sourceDimensions,
                  receipts.allSatisfy({ $0.sourceDimensions == measured }) else { throw ResourceProviderError.integrityMismatch }
            try measured.validate(clientDimensions: declaration?.clientImageDimensions)
            dimensions = measured
            facts = Dictionary(uniqueKeysWithValues: receipts.map { ($0.size, $0.facts) })
        }
        try await database.transaction { transaction in
            guard let sql=transaction as? any SQLDatabase,
                  try await sql.raw("SELECT 1 FROM im.media_objects WHERE media_id=\(bind: mediaID) AND state='scanning' FOR UPDATE").first() != nil
            else { throw ResourceProviderError.preconditionFailed }
            guard try await sql.raw("SELECT 1 FROM im.resource_catalog WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation)").first() != nil else { throw ResourceProviderError.preconditionFailed }
            if let dimensions {
                try await sql.raw("""
                    UPDATE im.resource_catalog SET pixel_width=\(bind: dimensions.width),pixel_height=\(bind: dimensions.height)
                    WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation)
                    """).run()
            }
            for (size, receipt) in facts {
                guard receipt.reference == outputs[size] else { throw ResourceProviderError.integrityMismatch }
                try await sql.raw("""
                    UPDATE im.resource_variants SET state='ready',byte_count=\(bind: receipt.byteCount),sha256=\(bind: receipt.sha256)
                    WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation)
                        AND recipe=\(bind: recipe.rawValue) AND recipe_version=1 AND size=\(bind: size)
                    """).run()
            }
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

    private func verifyPreviews(_ manifest: ResourcePreviewManifest, original: ResourcePixelDimensions,
                                outputs: [Int: StoredObjectReference]) async throws -> [Int: StoredObjectFacts] {
        var facts: [Int: StoredObjectFacts] = [:]
        var data: [Int: Data] = [:]
        do {
            for (size, part) in [(320, manifest.thumbnail), (1280, manifest.poster)] {
                guard let reference = outputs[size] else { throw ResourceTransformError.contentRejected }
                let stream = try await registry.storage(for: reference.binding).read(reference)
                var bytes = Data()
                while let chunk = try await stream.next() {
                    guard chunk.count <= part.byteCount - Int64(bytes.count) else { throw ResourceTransformError.contentRejected }
                    bytes.append(chunk)
                }
                let digest = Data(SHA256.hash(data: bytes))
                guard Int64(bytes.count) == part.byteCount, digest == (try part.checksum.sha256WireBytes())
                else { throw ResourceTransformError.contentRejected }
                data[size] = bytes
                facts[size] = try .init(reference: reference, byteCount: part.byteCount, sha256: digest)
            }
            guard let thumbnail = data[320], let poster = data[1280],
                  let previews = try? ResourceClientPreviews(thumbnailJPEG: thumbnail, posterJPEG: poster),
                  previews.matches(original) else { throw ResourceTransformError.contentRejected }
            return facts
        } catch ResourceProviderError.notFound { throw ResourceTransformError.contentRejected }
          catch ResourceProviderError.integrityMismatch { throw ResourceTransformError.contentRejected }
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

    static func publishCopies(sql: any SQLDatabase, mediaID: UUID, generation: Int64, copies: [Int: StoredObjectFacts]) async throws {
        for (size, copy) in copies {
            let encoded = String(decoding: try ServerJSON.encode(copy.reference), as: UTF8.self)
            guard try await sql.raw("""
                UPDATE im.resource_variants SET state='ready',byte_count=\(bind: copy.byteCount),sha256=\(bind: copy.sha256)
                WHERE media_id=\(bind: mediaID) AND generation=\(bind: generation) AND recipe='preview' AND recipe_version=1
                  AND size=\(bind: size) AND reference_json=\(bind: encoded)::jsonb AND state<>'deleted'
                RETURNING 1
                """).first() != nil else { throw ResourceProviderError.preconditionFailed }
        }
    }
}

private struct PreviewPlacement: Decodable {
    let size: Int
    let reference: String
    let bytes: Int64
    let sha256: Data
}
