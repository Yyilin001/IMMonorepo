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
    let transformer:any ResourceTransformer
    let allocate:@Sendable (StorageBinding) throws -> StoredObjectReference
    public init(database:any Database,registry:ResourceStorageRegistry,transformer:any ResourceTransformer,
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
        let clientPreviews: ResourceClientPreviews?
        switch session.usageKind {
        case "user_avatar", "group_avatar":
            recipe = .avatar
            clientPreviews = nil
        case "message_attachment":
            recipe = .preview
            if let declaration {
                // Uploads never start an image worker. Attachments without
                // client previews retain their original only.
                guard let previews = declaration.clientPreviews else { return }
                guard declaration.contentType == session.contentType,
                      declaration.mediaID.uuidValue == mediaID,
                      declaration.byteCount == input.byteCount,
                      declaration.checksum.value == input.sha256.map({ String(format: "%02x", $0) }).joined()
                else { throw ResourceTransformError.contentRejected }
                clientPreviews = previews
            } else {
                // Server-side forwards/imports have no uploading client.
                guard session.contentType.hasPrefix("image/") else { return }
                clientPreviews = nil
            }
        default: throw ResourceProviderError.configurationInvalid
        }
        let sizes=recipe == .avatar ? [128,256] : [320,1280]
        // Resource mutex prevents an intent appearing after GC has collected its output set.
        let rows = try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase,
                  try await sql.raw("SELECT 1 FROM im.media_objects WHERE media_id=\(bind: mediaID) AND state='scanning' FOR UPDATE").first() != nil
            else { throw ResourceProviderError.preconditionFailed }
            for size in sizes {
                let reference=try allocate(input.reference.binding)
                let json=String(decoding:try ServerJSON.encode(reference),as:UTF8.self)
                try await sql.raw("""
                    INSERT INTO im.resource_variants(variant_id,media_id,generation,recipe,size,reference_json,created_at)
                    VALUES(\(bind: UUID()),\(bind: mediaID),\(bind: session.generation),\(bind: recipe.rawValue),\(bind: size),\(bind: json)::jsonb,clock_timestamp())
                    ON CONFLICT(media_id,generation,recipe,recipe_version,size) DO NOTHING
                    """).run()
            }
            return try await sql.raw("SELECT size,reference_json::text AS reference,state FROM im.resource_variants WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation) AND recipe=\(bind: recipe.rawValue) AND recipe_version=1").all(decoding:VariantOutputRow.self)
        }
        guard rows.count==sizes.count else { throw ResourceProviderError.configurationInvalid }
        if rows.allSatisfy({$0.state=="ready"}) { return }
        let outputs=try Dictionary(uniqueKeysWithValues:rows.map { ($0.size,try ServerJSON.decode(StoredObjectReference.self,from:Data($0.reference.utf8))) })
        let facts: [Int: StoredObjectFacts]
        let dimensions: ResourceImageDimensions?
        if let clientPreviews {
            facts = try await Self.storePreviews(clientPreviews, outputs: outputs, registry: registry)
            // The preview frame is not a measurement of the original.
            dimensions = nil
        } else {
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

    static func storePreviews(_ previews: ResourceClientPreviews, outputs: [Int: StoredObjectReference], registry: ResourceStorageRegistry) async throws -> [Int: StoredObjectFacts] {
        var facts: [Int: StoredObjectFacts] = [:]
        for (size, data) in [(320, previews.thumbnailJPEG), (1280, previews.posterJPEG)] {
            guard let reference = outputs[size] else { throw ResourceProviderError.configurationInvalid }
            let sha256 = Data(SHA256.hash(data: data))
            let byteCount = Int64(data.count)
            let storage = try registry.storage(for: reference.binding)
            let reader = BoundedDataChunkReader(data)
            let written = try await storage.write(reference, byteCount: byteCount, sha256: sha256,
                bytes: ResourceByteStream { await reader.next() })
            guard written.reference == reference, written.byteCount == byteCount, written.sha256 == sha256 else {
                throw ResourceProviderError.integrityMismatch
            }
            facts[size] = written
        }
        return facts
    }
}

private actor BoundedDataChunkReader {
    private let data: Data
    private var offset = 0
    init(_ data: Data) { self.data = data }
    func next() -> Data? {
        guard offset < data.count else { return nil }
        let end = min(offset + 65_536, data.count)
        defer { offset = end }
        return data.subdata(in: offset..<end)
    }
}
private struct VariantResourceRow:Decodable {
    let generation:Int64;let usageKind:String;let contentType:String;let uploadRequest:String?
    enum CodingKeys:String,CodingKey { case generation,usageKind="usage_kind",contentType="content_type",uploadRequest="upload_request" }
}
private struct VariantOutputRow:Decodable { let size:Int;let reference:String;let state:String }
