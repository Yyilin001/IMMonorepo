import Foundation
import IMCore
import IMServerApplication

/// Only the service publishes originals. Client PUTs target staging or reserved previews.
/// A single verification pass binds SHA-256 to exact staging versions. OSS then
/// performs the copy without a local spool or a second full-body transfer.
extension OSSUploadTransport: NativeUploadPublishing {
    public func publish(mediaID: MediaID, parts: [ResourceUploadPart], expected: StoredObjectFacts) async throws -> StoredObjectFacts {
        let storage = OSSObjectStorage(client: client)
        let destination = try storage.key(expected.reference)
        let sources: [CopySource]
        let verified: ResourceByteStream
        if parts.isEmpty {
            let path = key(mediaID)
            let head = try await client.head(key: path)
            guard head.byteCount == expected.byteCount else { throw ResourceProviderError.integrityMismatch }
            sources = [.init(key: path, etag: head.etag)]
            verified = try await client.read(key: path, expectedBytes: expected.byteCount,
                                             expectedHash: expected.sha256, expectedETag: head.etag)
        } else {
            let checksum = try ResourceChecksum(value: OSSSigner.hex(expected.sha256))
            verified = try await completedParts(mediaID: mediaID, byteCount: expected.byteCount, checksum: checksum, parts: parts)
            sources = try parts.map { part in
                guard let etag = part.receipt else { throw ResourceProviderError.preconditionFailed }
                return CopySource(key: partKey(mediaID: mediaID, checksum: checksum, number: part.number), etag: etag)
            }
        }
        var blocks = ResourceBlockHasher()
        while let chunk = try await verified.next() {
            try Task.checkCancellation()
            try blocks.update(chunk)
        }
        let manifest = try blocks.manifest(verifiedChecksum: .init(sha256WireBytes: expected.sha256))
        let copy = try await storage.copyVerified(sources, destination: destination, expected: expected)
        return try .init(reference: copy.reference, byteCount: copy.byteCount, sha256: copy.sha256, blockManifest: manifest)
    }
}

private struct CopySource {
    let key: String
    let etag: String
    func headers(bucket: String) -> [String: String] {
        ["x-oss-copy-source": "/" + bucket + "/" + OSSSigner.encode(key, preserveSlash: true),
         "x-oss-copy-source-if-match": etag]
    }
}

extension OSSObjectStorage: NativeObjectCopying {
    public func copy(_ source: StoredObjectFacts, to destination: StoredObjectReference) async throws -> StoredObjectFacts {
        let path = try key(source.reference)
        guard source.reference != destination else { throw ResourceProviderError.preconditionFailed }
        let head = try await client.head(key: path)
        guard head.byteCount == source.byteCount, head.headers["x-oss-meta-im-sha256"] == OSSSigner.hex(source.sha256)
        else { throw ResourceProviderError.integrityMismatch }
        return try await copyVerified([.init(key: path, etag: head.etag)], destination: key(destination),
            expected: .init(reference: destination, byteCount: source.byteCount, sha256: source.sha256))
    }

    fileprivate func copyVerified(_ sources: [CopySource], destination: String, expected: StoredObjectFacts) async throws -> StoredObjectFacts {
        let metadata = ["x-oss-forbid-overwrite": "true", "x-oss-object-acl": "private",
                        "content-type": "application/octet-stream", "x-oss-meta-im-sha256": OSSSigner.hex(expected.sha256)]
        do {
            if sources.count == 1, let source = sources.first {
                var headers = metadata
                headers["x-oss-metadata-directive"] = "REPLACE"
                headers.merge(source.headers(bucket: client.configuration.bucket)) { _, value in value }
                let response = try await client.request("PUT", key: destination, headers: headers)
                try OSSClient.require(response)
                guard String(decoding: response.body, as: UTF8.self).contains("<CopyObjectResult")
                else { throw ResourceProviderError.operationOutcomeUnknown }
            } else {
                try await compose(sources, destination: destination, metadata: metadata)
            }
        } catch ResourceProviderError.preconditionFailed {
            // Concurrent completion is acceptable only for the exact same object.
        }
        let observed: StoredObjectFacts
        do { observed = try await inspect(expected.reference) }
        catch ResourceProviderError.notFound { throw ResourceProviderError.preconditionFailed }
        guard observed == expected else { throw ResourceProviderError.integrityMismatch }
        return observed
    }

    private func compose(_ sources: [CopySource], destination: String, metadata: [String: String]) async throws {
        guard (2...32).contains(sources.count) else { throw ResourceProviderError.preconditionFailed }
        let start = try await client.request("POST", key: destination, query: ["uploads": ""], headers: metadata)
        try OSSClient.require(start)
        // The provider returns one opaque ID, never evaluated as XML or interpolated directly into a URL.
        let xml = String(decoding: start.body, as: UTF8.self)
        guard let open = xml.range(of: "<UploadId>"),
              let close = xml.range(of: "</UploadId>", range: open.upperBound..<xml.endIndex)
        else { throw ResourceProviderError.operationOutcomeUnknown }
        let id = String(xml[open.upperBound..<close.lowerBound])
        guard (1...1024).contains(id.utf8.count), !id.contains("<") else { throw ResourceProviderError.operationOutcomeUnknown }
        do {
            for (index, source) in sources.enumerated() {
                try Task.checkCancellation()
                let response = try await client.request("PUT", key: destination,
                    query: ["uploadId": id, "partNumber": String(index + 1)],
                    headers: source.headers(bucket: client.configuration.bucket))
                try OSSClient.require(response)
                guard String(decoding: response.body, as: UTF8.self).contains("<CopyPartResult")
                else { throw ResourceProviderError.operationOutcomeUnknown }
            }
            let completion = try await client.request("POST", key: destination, query: ["uploadId": id],
                headers: ["x-oss-complete-all": "yes", "x-oss-forbid-overwrite": "true"])
            try OSSClient.require(completion)
            guard String(decoding: completion.body, as: UTF8.self).contains("<CompleteMultipartUploadResult")
            else { throw ResourceProviderError.operationOutcomeUnknown }
        } catch {
            // This upload ID belongs to this attempt only. An abort cannot delete a published object.
            _ = try? await client.request("DELETE", key: destination, query: ["uploadId": id])
            throw error
        }
    }
}
