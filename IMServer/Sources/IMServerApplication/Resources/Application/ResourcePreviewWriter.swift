import Foundation
import IMCore

enum ResourcePreviewWriter {
    static func storePreviews(_ previews: ResourceClientPreviews, outputs: [Int: StoredObjectReference], registry: ResourceStorageRegistry) async throws -> [Int: StoredObjectFacts] {
        let manifest = try ResourcePreviewManifest(previews)
        var facts: [Int: StoredObjectFacts] = [:]
        for (size, data) in [(320, previews.thumbnailJPEG), (1280, previews.posterJPEG)] {
            guard let reference = outputs[size] else { throw ResourceProviderError.configurationInvalid }
            let sha256 = try (size == 320 ? manifest.thumbnail : manifest.poster).checksum.sha256WireBytes()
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
