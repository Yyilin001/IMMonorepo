import Foundation
import IMCore
import IMServerApplication

public struct OSSUploadTransport: BackgroundUploadTransport {
    public var binding: StorageBinding { client.configuration.binding }
    public let capabilities = ResourceTransportCapabilities(modes: [.httpPartPut, .httpPut], maximumBytes: 256 * 1_024 * 1_024)
    let client: OSSClient
    public init(client: OSSClient) { self.client = client }

    func key(_ mediaID: MediaID) -> String {
        client.configuration.prefix + "uploads/" + mediaID.description
    }
    public func plan(mode: ResourceTransferMode, mediaID: MediaID, contentType: String, byteCount: Int64,
                     checksum: ResourceChecksum, expiresAt: Date) async throws -> ResourceTransferPlan {
        guard mode == .httpPut, byteCount > 0, byteCount <= capabilities.maximumBytes else {
            throw ResourceProviderError.unsupportedCapability
        }
        let signed = try await signedPut(key: key(mediaID), contentType: contentType, byteCount: byteCount, expiresAt: expiresAt)
        return try .init(mode: .httpPut, url: signed.url, headers: signed.headers,
            expiresAt: expiresAt, expectedByteCount: byteCount, checksum: checksum)
    }

    func signedPut(key: String, contentType: String, byteCount: Int64, expiresAt: Date, checksum: ResourceChecksum? = nil) async throws -> (url: URL, headers: [ResourceTransferHeader]) {
        var headers = ["content-type": contentType, "x-oss-forbid-overwrite": "true", "x-oss-object-acl": "private"]
        if let checksum { headers["x-oss-meta-im-sha256"] = checksum.value }
        var signedHeaders = headers
        signedHeaders["content-length"] = String(byteCount)
        let url = try await client.signer().presignedURL(endpoint: client.configuration.clientEndpoint,
            method: "PUT", key: key, headers: signedHeaders, additionalHeaders: ["content-length"],
            now: Date(), expiresAt: expiresAt)
        return (url, try headers.sorted { $0.key < $1.key }.map { try .init(name: $0.key, value: $0.value) })
    }
    public func backgroundPlans(mode: ResourceTransferMode, mediaID: MediaID, contentType: String, byteCount: Int64,
        checksum: ResourceChecksum, requestedParts: [Int], sessionID: MediaUploadSessionID,
        generation: Int64, issuedAt: Date, expiresAt: Date) async throws -> [ResourceTransferPlan] {
        if mode == .httpPartPut {
            return try await makePartPlans(mediaID: mediaID, contentType: contentType, byteCount: byteCount,
                checksum: checksum, requestedParts: requestedParts, expiresAt: expiresAt) { number in
                try .init(id: UUID(), sessionID: sessionID, generation: generation, mediaID: mediaID,
                    partNumber: number, issuedAt: issuedAt, expiresAt: expiresAt)
            }
        }
        guard mode == .httpPut, requestedParts.isEmpty else { throw ResourceProviderError.unsupportedCapability }
        let grant = try ResourceBackgroundAuthorization(id: UUID(), sessionID: sessionID, generation: generation,
            mediaID: mediaID, scope: .whole(byteCount: byteCount, checksum: checksum), issuedAt: issuedAt, expiresAt: expiresAt)
        let signed = try await plan(mode: mode, mediaID: mediaID, contentType: contentType,
            byteCount: byteCount, checksum: checksum, expiresAt: expiresAt)
        return [try .init(mode: mode, url: signed.url, headers: signed.headers, expiresAt: expiresAt,
            expectedByteCount: byteCount, checksum: checksum, backgroundAuthorization: grant)]
    }

    public func completedBytes(mediaID: MediaID, byteCount: Int64) async throws -> ResourceByteStream {
        try await client.read(key: key(mediaID), expectedBytes: byteCount)
    }
    public func importBytes(mediaID: MediaID, contentType: String, byteCount: Int64, bytes: ResourceByteStream) async throws {
        guard byteCount > 0, byteCount <= capabilities.maximumBytes else { throw ResourceProviderError.unsupportedCapability }
        let file = try await ResourceSpoolFile.create(bytes: bytes, byteCount: byteCount)
        do {
            let response = try await client.request("PUT", key: key(mediaID),
                headers: ["content-type": contentType, "x-oss-forbid-overwrite": "true", "x-oss-object-acl": "private"],
                body: file.stream(), byteCount: byteCount)
            if response.status != 409 && response.status != 412 { try OSSClient.require(response) }
            // Import retry must prove the existing staging object is the same content.
            let stored = try await client.read(key: key(mediaID), expectedBytes: byteCount, expectedHash: file.sha256)
            while let _ = try await stored.next() {}
            await file.remove()
        } catch { await file.remove(); throw error }
    }
    public func abort(mediaID: MediaID) async throws { try await client.tombstone(key: key(mediaID)) }
}

extension OSSObjectStorage: DirectPreviewUploading {
    public func previewPlan(_ reference: StoredObjectReference, part: ResourcePreviewManifest.Part,
                            expiresAt: Date) async throws -> ResourceTransferPlan {
        let signed = try await OSSUploadTransport(client: client).signedPut(key: key(reference), contentType: "image/jpeg",
            byteCount: part.byteCount, expiresAt: expiresAt, checksum: part.checksum)
        return try .init(mode: .httpPut, url: signed.url, headers: signed.headers, expiresAt: expiresAt,
                         expectedByteCount: part.byteCount, checksum: part.checksum)
    }
}
