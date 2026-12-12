import Crypto
import Foundation
import IMCore

package enum ResourcePreviewWriter {
    static func validate(_ bytes: Data, part: ResourcePreviewManifest.Part, size: Int,
                         dimensions: ResourcePixelDimensions) throws {
        guard Int64(bytes.count) == part.byteCount,
              try Data(SHA256.hash(data: bytes)) == part.checksum.sha256WireBytes()
        else { throw ResourceProviderError.integrityMismatch }
        // A malformed JPEG whose hash matches the declaration cannot be repaired
        // by allocating another destination for the very same bytes.
        guard ResourceClientPreviews.accepts(bytes, size: size, original: dimensions)
        else { throw ResourceValidationError.invalidUploadRequest }
    }

    static func readVerified(_ reference: StoredObjectReference, part: ResourcePreviewManifest.Part, size: Int,
                             dimensions: ResourcePixelDimensions, storage: any ObjectStorage) async throws -> StoredObjectFacts {
        let stream = try await storage.read(reference)
        var bytes = Data()
        while let chunk = try await stream.next() {
            guard !chunk.isEmpty, Int64(chunk.count) <= part.byteCount - Int64(bytes.count)
            else { throw ResourceProviderError.integrityMismatch }
            bytes.append(chunk)
        }
        try validate(bytes, part: part, size: size, dimensions: dimensions)
        return try .init(reference: reference, byteCount: part.byteCount, sha256: part.checksum.sha256WireBytes())
    }

    /// A missing optional chat rendition never blocks the original or its sibling.
    package static func verify(_ manifest: ResourcePreviewManifest, dimensions: ResourcePixelDimensions,
                               avatar: Bool, outputs: [Int: StoredObjectReference],
                               registry: ResourceStorageRegistry) async throws -> [Int: StoredObjectFacts] {
        var results: [Int: StoredObjectFacts] = [:]
        for slot in ResourcePreviewSlot.allCases {
            let key = slot.size(avatar: false)
            guard let reference = outputs[key] else { continue }
            do {
                results[key] = try await readVerified(reference, part: manifest[slot], size: slot.size(avatar: avatar),
                    dimensions: dimensions, storage: registry.storage(for: reference.binding))
            } catch is CancellationError { throw CancellationError() }
              catch ResourceProviderError.notFound { continue }
              catch ResourceProviderError.integrityMismatch { continue }
              catch ResourceValidationError.invalidUploadRequest { continue }
              catch {
                try Task.checkCancellation()
                if avatar { throw error }
            }
        }
        if avatar && results.count != 2 { throw ResourceProviderError.integrityMismatch }
        return results
    }

    static func store(_ data: Data, part: ResourcePreviewManifest.Part, reference: StoredObjectReference,
                      storage: any ObjectStorage) async throws -> StoredObjectFacts {
        let reader = BoundedDataChunkReader(data)
        let digest = try part.checksum.sha256WireBytes()
        let written = try await storage.write(reference, byteCount: part.byteCount, sha256: digest,
            bytes: ResourceByteStream { await reader.next() })
        guard written.reference == reference, written.byteCount == part.byteCount, written.sha256 == digest
        else { throw ResourceProviderError.integrityMismatch }
        return written
    }

    static func storePreviews(_ previews: ResourceClientPreviews, outputs: [Int: StoredObjectReference],
                              registry: ResourceStorageRegistry) async throws -> [Int: StoredObjectFacts] {
        let manifest = try ResourcePreviewManifest(previews)
        var facts: [Int: StoredObjectFacts] = [:]
        for slot in ResourcePreviewSlot.allCases {
            let key = slot.size(avatar: false)
            guard let reference = outputs[key] else { throw ResourceProviderError.configurationInvalid }
            facts[key] = try await store(previews[slot], part: manifest[slot], reference: reference,
                storage: registry.storage(for: reference.binding))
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
