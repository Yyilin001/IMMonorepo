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
        let recipe:ResourceRecipe
        switch session.usageKind {
        case "user_avatar","group_avatar": recipe = .avatar
        case "message_attachment":
            if session.contentType.hasPrefix("video/") {
                _ = try await prepareClientPreview(mediaID: mediaID, session: session, input: input, persistImageDimensions: false)
                return
            }
            guard session.contentType.hasPrefix("image/") else { return }
            if try await prepareClientPreview(mediaID: mediaID, session: session, input: input, persistImageDimensions: true) {
                return
            }
            recipe = .preview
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
        let receipts=try await transformer.transform(input:input,recipe:recipe,outputs:outputs,registry:registry)
        guard Set(receipts.map(\.size))==Set(sizes), receipts.count==sizes.count,
              let dimensions = receipts.first?.sourceDimensions,
              receipts.allSatisfy({ $0.sourceDimensions == dimensions }) else { throw ResourceProviderError.integrityMismatch }
        let declaration = try session.uploadRequest.map { try ServerJSON.decode(ResourceUploadRequest.self, from: Data($0.utf8)) }
        try dimensions.validate(clientDimensions: declaration?.clientImageDimensions)
        try await database.transaction { transaction in
            guard let sql=transaction as? any SQLDatabase,
                  try await sql.raw("SELECT 1 FROM im.media_objects WHERE media_id=\(bind: mediaID) AND state='scanning' FOR UPDATE").first() != nil
            else { throw ResourceProviderError.preconditionFailed }
            guard try await sql.raw("SELECT 1 FROM im.resource_catalog WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation)").first() != nil else { throw ResourceProviderError.preconditionFailed }
            try await sql.raw("""
                UPDATE im.resource_catalog SET pixel_width=\(bind: dimensions.width),pixel_height=\(bind: dimensions.height)
                WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation)
                """).run()
            for receipt in receipts {
                guard receipt.facts.reference==outputs[receipt.size] else { throw ResourceProviderError.integrityMismatch }
                try await sql.raw("UPDATE im.resource_variants SET state='ready',byte_count=\(bind: receipt.facts.byteCount),sha256=\(bind: receipt.facts.sha256) WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation) AND recipe=\(bind: recipe.rawValue) AND size=\(bind: receipt.size)").run()
            }
        }
    }

    @discardableResult
    private func prepareClientPreview(
        mediaID: UUID,
        session: VariantResourceRow,
        input: StoredObjectFacts,
        persistImageDimensions: Bool
    ) async throws -> Bool {
        let declaration = try session.uploadRequest.map { try ServerJSON.decode(ResourceUploadRequest.self, from: Data($0.utf8)) }
        guard let posterJPEG = declaration?.clientPosterJPEG,
              (4...ResourceUploadRequest.maximumClientPosterBytes).contains(posterJPEG.count),
              posterJPEG[posterJPEG.startIndex] == 0xFF,
              posterJPEG[posterJPEG.index(after: posterJPEG.startIndex)] == 0xD8 else { return false }
        let clientDimensions = declaration?.clientImageDimensions
        if persistImageDimensions, clientDimensions == nil {
            return false
        }
        let recipe = ResourceRecipe.preview
        let sizes = [320, 1280]
        let rows = try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase,
                  try await sql.raw("SELECT 1 FROM im.media_objects WHERE media_id=\(bind: mediaID) AND state='scanning' FOR UPDATE").first() != nil
            else { throw ResourceProviderError.preconditionFailed }
            for size in sizes {
                let reference = try allocate(input.reference.binding)
                let json = String(decoding: try ServerJSON.encode(reference), as: UTF8.self)
                try await sql.raw("""
                    INSERT INTO im.resource_variants(variant_id,media_id,generation,recipe,size,reference_json,created_at)
                    VALUES(\(bind: UUID()),\(bind: mediaID),\(bind: session.generation),\(bind: recipe.rawValue),\(bind: size),\(bind: json)::jsonb,clock_timestamp())
                    ON CONFLICT(media_id,generation,recipe,recipe_version,size) DO NOTHING
                    """).run()
            }
            return try await sql.raw("SELECT size,reference_json::text AS reference,state FROM im.resource_variants WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation) AND recipe=\(bind: recipe.rawValue) AND recipe_version=1").all(decoding: VariantOutputRow.self)
        }
        guard rows.count == sizes.count else { throw ResourceProviderError.configurationInvalid }
        if rows.allSatisfy({ $0.state == "ready" }) { return true }
        let outputs = try Dictionary(uniqueKeysWithValues: rows.map { ($0.size, try ServerJSON.decode(StoredObjectReference.self, from: Data($0.reference.utf8))) })
        let sha256 = Data(SHA256.hash(data: posterJPEG))
        let byteCount = Int64(posterJPEG.count)
        for size in sizes {
            guard let reference = outputs[size] else { throw ResourceProviderError.configurationInvalid }
            let storage = try registry.storage(for: reference.binding)
            let reader = BoundedDataChunkReader(posterJPEG)
            let written = try await storage.write(
                reference,
                byteCount: byteCount,
                sha256: sha256,
                bytes: ResourceByteStream { await reader.next() }
            )
            guard written.reference == reference, written.byteCount == byteCount, written.sha256 == sha256 else {
                throw ResourceProviderError.integrityMismatch
            }
        }
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase,
                  try await sql.raw("SELECT 1 FROM im.media_objects WHERE media_id=\(bind: mediaID) AND state='scanning' FOR UPDATE").first() != nil
            else { throw ResourceProviderError.preconditionFailed }
            guard try await sql.raw("SELECT 1 FROM im.resource_catalog WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation)").first() != nil else { throw ResourceProviderError.preconditionFailed }
            if persistImageDimensions, let dimensions = clientDimensions {
                try await sql.raw("""
                    UPDATE im.resource_catalog SET pixel_width=\(bind: dimensions.width),pixel_height=\(bind: dimensions.height)
                    WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation)
                    """).run()
            }
            for size in sizes {
                try await sql.raw("UPDATE im.resource_variants SET state='ready',byte_count=\(bind: byteCount),sha256=\(bind: sha256) WHERE media_id=\(bind: mediaID) AND generation=\(bind: session.generation) AND recipe=\(bind: recipe.rawValue) AND size=\(bind: size)").run()
            }
        }
        return true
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
