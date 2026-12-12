import Foundation

/// A provider explicitly permits the OS to retain one redirect-free GET request.
/// Its signed object capability binds this opaque grant to the exact bytes.
/// This descriptor contains no URL, login credentials or internal storage handle.
public struct ResourceBackgroundDownloadAuthorization: Equatable, Codable, Sendable {
    public let id: UUID
    public let expectedByteCount: Int64
    public let checksum: ResourceChecksum
    /// The expected size and checksum always identify the complete immutable object.
    public let byteRange: ResourceByteRange?
    public let requestGeneration: UUID?
    public let manifestDigest: ResourceChecksum?
    public let issuedAtMilliseconds: Int64
    public let expiresAtMilliseconds: Int64

    public init(id: UUID, expectedByteCount: Int64, checksum: ResourceChecksum,
                issuedAt: Date, expiresAt: Date, byteRange: ResourceByteRange? = nil,
                requestGeneration: UUID? = nil, manifestDigest: ResourceChecksum? = nil) throws {
        try self.init(id: id, expectedByteCount: expectedByteCount, checksum: checksum,
            issuedAtMilliseconds: ResourceTime.milliseconds(issuedAt),
            expiresAtMilliseconds: ResourceTime.milliseconds(expiresAt), byteRange: byteRange,
            requestGeneration: requestGeneration, manifestDigest: manifestDigest)
    }

    private init(id: UUID, expectedByteCount: Int64, checksum: ResourceChecksum,
                 issuedAtMilliseconds: Int64, expiresAtMilliseconds: Int64,
                 byteRange: ResourceByteRange?, requestGeneration: UUID?, manifestDigest: ResourceChecksum?) throws {
        guard expectedByteCount > 0, expectedByteCount <= 512 * 1_024 * 1_024,
              issuedAtMilliseconds > 0, expiresAtMilliseconds > issuedAtMilliseconds,
              expiresAtMilliseconds - issuedAtMilliseconds <= 900_000
        else { throw ResourceValidationError.invalidTransferPlan }
        guard (byteRange == nil) == (requestGeneration == nil),
              (byteRange == nil) == (manifestDigest == nil),
              byteRange.map({ $0.upperBound < expectedByteCount }) ?? true
        else { throw ResourceValidationError.invalidTransferPlan }
        self.byteRange = byteRange
        self.requestGeneration = requestGeneration
        self.manifestDigest = manifestDigest
        self.id = id; self.expectedByteCount = expectedByteCount; self.checksum = checksum
        self.issuedAtMilliseconds = issuedAtMilliseconds; self.expiresAtMilliseconds = expiresAtMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case id, expectedByteCount, checksum, issuedAtMilliseconds, expiresAtMilliseconds, byteRange, requestGeneration, manifestDigest
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: c.decode(UUID.self, forKey: .id),
            expectedByteCount: c.decode(Int64.self, forKey: .expectedByteCount),
            checksum: c.decode(ResourceChecksum.self, forKey: .checksum),
            issuedAtMilliseconds: c.decode(Int64.self, forKey: .issuedAtMilliseconds),
            expiresAtMilliseconds: c.decode(Int64.self, forKey: .expiresAtMilliseconds),
            byteRange: c.decodeIfPresent(ResourceByteRange.self, forKey: .byteRange),
            requestGeneration: c.decodeIfPresent(UUID.self, forKey: .requestGeneration),
            manifestDigest: c.decodeIfPresent(ResourceChecksum.self, forKey: .manifestDigest))
    }
}
