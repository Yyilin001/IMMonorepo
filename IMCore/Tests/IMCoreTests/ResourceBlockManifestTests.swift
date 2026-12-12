import Crypto
import Foundation
import IMCore
import Testing

struct ResourceBlockManifestTests {
    private func digest(_ bytes: Data) throws -> ResourceChecksum {
        try .init(sha256WireBytes: Data(SHA256.hash(data: bytes)))
    }

    @Test func capabilitiesApplyOrderedMIMEAndIndependentAvatarLimits() throws {
        let capabilities = try ResourceCapabilities(uploadModes: [.httpPut], maximumBytes: 4_000_000,
            allowedUsages: [.messageAttachment, .userAvatar], maximumParts: 0, backgroundTransfer: false,
            maximumImageBytes: 10_000, supportsRange: true)
        #expect(capabilities.maximumUploadBytes(for: .messageAttachment, contentType: "image/png") == 10_000)
        #expect(capabilities.maximumUploadBytes(for: .messageAttachment, contentType: "video/mp4") == 4_000_000)
        #expect(capabilities.maximumUploadBytes(for: .messageAttachment, contentType: "audio/mp4") == 4_000_000)
        #expect(capabilities.maximumUploadBytes(for: .messageAttachment, contentType: "application/zip") == 4_000_000)
        #expect(capabilities.maximumUploadBytes(for: .messageAttachment, contentType: "video/*") == nil)
        let avatar = try #require(capabilities.maximumUploadBytes(for: .userAvatar, contentType: "image/jpeg"))
        #expect(avatar == 262_144)
        #expect(capabilities.maximumUploadBytes(for: .userAvatar, contentType: "image/png") == nil)
        #expect(capabilities.maximumUploadBytes(for: .groupAvatar, contentType: "image/jpeg") == nil)
        #expect(capabilities.rangeBlockBytes == ResourceBlockManifest.blockByteCount)
        #expect(capabilities.maximumAttachments == MessageCommandLimits.maxMediaAttachments)
        #expect(try JSONDecoder().decode(ResourceCapabilities.self, from: JSONEncoder().encode(capabilities)) == capabilities)
    }

    @Test func previewMessagesIdentifyExactlyOneBoundedSlot() throws {
        let session = try ResourceUploadSession(locator: .init(home: .account(.init(uuid: UUID())), sessionID: .init(uuid: UUID())),
            mediaID: .init(uuid: UUID()), generation: 1, state: .completed, resourceState: .ready,
            expiresAt: .distantFuture, bindableUntil: .distantFuture)
        for slot in ResourcePreviewSlot.allCases {
            let bytes = Data(repeating: 0x16, count: slot.maximumBytes)
            let submission = ResourcePreviewSubmission(session: session, slot: slot, bytes: bytes)
            let decoded = try JSONDecoder().decode(ResourcePreviewSubmission.self, from: JSONEncoder().encode(submission))
            #expect(decoded.slot == slot && decoded.bytes == bytes && !decoded.confirm)
            for invalid in [ResourcePreviewSubmission(session: session, slot: slot, bytes: bytes, confirm: true),
                            ResourcePreviewSubmission(session: session, slot: slot, bytes: bytes + Data([0]))] {
                #expect(throws: ResourceValidationError.invalidUploadRequest) {
                    try JSONDecoder().decode(ResourcePreviewSubmission.self, from: JSONEncoder().encode(invalid))
                }
            }
        }
    }

    @Test func boundedManifestIsIndependentOfStreamChunking() throws {
        let head = Data(repeating: 1, count: 1_048_576)
        let tail = Data(repeating: 2, count: 173)
        let bytes = head + tail
        var accumulator = ResourceBlockHasher()
        try accumulator.update(bytes.prefix(13))
        try accumulator.update(bytes.dropFirst(13))
        let manifest = try accumulator.manifest(verifiedChecksum: digest(bytes))
        #expect(try manifest.blockChecksums == [digest(head), digest(tail)])
        #expect(try manifest.containsWholeBlocks(.init(lowerBound: 1_048_576, upperBound: Int64(bytes.count - 1))))
        #expect(try !manifest.containsWholeBlocks(.init(lowerBound: 1, upperBound: 2)))
        #expect(try !manifest.containsWholeBlocks(.init(lowerBound: 0, upperBound: Int64.max - 1)))
        let wire = try JSONEncoder().encode(manifest)
        #expect(try JSONDecoder().decode(ResourceBlockManifest.self, from: wire) == manifest)
        var json = try #require(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        json["hashes"] = Data(repeating: 3, count: 64).base64EncodedString()
        #expect(throws: ResourceValidationError.invalidDescriptor) {
            try JSONDecoder().decode(ResourceBlockManifest.self, from: JSONSerialization.data(withJSONObject: json))
        }
        #expect(throws: ResourceValidationError.invalidDescriptor) {
            try ResourceBlockManifest(byteCount: Int64.max, checksum: manifest.checksum, blockChecksums: [])
        }
    }

    @Test func delegationBindsTheManifestAndExactInterval() throws {
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        let expiry = start.addingTimeInterval(60)
        let bytes = Data(repeating: 4, count: 1_048_593)
        var accumulator = ResourceBlockHasher()
        try accumulator.update(bytes)
        let index = try accumulator.manifest(verifiedChecksum: digest(bytes))
        let tail = try ResourceByteRange(lowerBound: 1_048_576, upperBound: 1_048_592)
        let grant = try ResourceBackgroundDownloadAuthorization(id: UUID(), expectedByteCount: index.byteCount,
            checksum: index.checksum, issuedAt: start, expiresAt: expiry, byteRange: tail, requestGeneration: UUID(),
            manifestDigest: index.digest)
        let url = try #require(URL(string: "https://example.invalid/asset"))
        let plan = try ResourceTransferPlan(mode: .httpRangeGet, url: url, expiresAt: expiry, expectedByteCount: 17,
            byteRange: tail, checksum: index.checksum, backgroundDownloadAuthorization: grant, blockManifest: index)
        let envelope = try MediaDownloadTargetEnvelope(plan: plan)
        #expect(try JSONDecoder().decode(MediaDownloadTargetEnvelope.self, from: JSONEncoder().encode(envelope)) == envelope)
        #expect(throws: ResourceValidationError.invalidTransferPlan) {
            try ResourceTransferPlan(mode: .httpGet, url: url, expiresAt: expiry, expectedByteCount: index.byteCount,
                checksum: index.checksum, backgroundDownloadAuthorization: grant, blockManifest: index)
        }
        #expect(throws: ResourceValidationError.invalidTransferPlan) {
            try ResourceTransferPlan(mode: .httpRangeGet, url: url, expiresAt: expiry, expectedByteCount: 17,
                byteRange: tail, checksum: index.checksum, backgroundDownloadAuthorization: grant)
        }
    }
}
