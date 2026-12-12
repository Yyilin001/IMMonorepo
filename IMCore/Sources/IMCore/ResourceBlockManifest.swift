import Crypto
import Foundation

/// Ordered SHA-256 commitments authenticated by the authority issuing a read plan.
/// The digest identifies the immutable byte layout. It is not an access grant.
public struct ResourceBlockManifest: Equatable, Sendable, Codable {
    public static let blockByteCount: Int64 = 1_048_576
    public static let maximumByteCount: Int64 = 512 * blockByteCount
    public let byteCount: Int64
    public let checksum: ResourceChecksum
    public let blockChecksums: [ResourceChecksum]
    public let digest: ResourceChecksum
    public var blockSize: Int64 { Self.blockByteCount }

    public init(byteCount: Int64, checksum: ResourceChecksum, blockChecksums: [ResourceChecksum]) throws {
        guard (1...Self.maximumByteCount).contains(byteCount),
              blockChecksums.count == Int((byteCount - 1) / Self.blockByteCount) + 1,
              blockChecksums.count != 1 || blockChecksums.first == checksum
        else { throw ResourceValidationError.invalidDescriptor }
        self.byteCount = byteCount
        self.checksum = checksum
        self.blockChecksums = blockChecksums
        var bytes = Data("im-resource-blocks-v1\0".utf8)
        for number in [byteCount, Self.blockByteCount] {
            withUnsafeBytes(of: number.bigEndian) { bytes.append(contentsOf: $0) }
        }
        bytes.append(try checksum.sha256WireBytes())
        for hash in blockChecksums { bytes.append(try hash.sha256WireBytes()) }
        digest = try .init(sha256WireBytes: Data(SHA256.hash(data: bytes)))
    }

    public func containsWholeBlocks(_ range: ResourceByteRange) -> Bool {
        range.upperBound < byteCount && range.lowerBound % blockSize == 0 &&
            (range.upperBound + 1 == byteCount || (range.upperBound + 1) % blockSize == 0)
    }

    /// At most 16 KiB of binary hashes. No unbounded array of JSON descriptors.
    private enum CodingKeys: String, CodingKey { case version, byteCount, checksum, hashes, digest }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(1, forKey: .version)
        try c.encode(byteCount, forKey: .byteCount)
        try c.encode(checksum, forKey: .checksum)
        var hashes = Data()
        for block in blockChecksums { hashes.append(try block.sha256WireBytes()) }
        try c.encode(hashes, forKey: .hashes)
        try c.encode(digest, forKey: .digest)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let bytes = try c.decode(Int64.self, forKey: .byteCount)
        let hashes = try c.decode(Data.self, forKey: .hashes)
        guard try c.decode(Int.self, forKey: .version) == 1,
              (1...Self.maximumByteCount).contains(bytes),
              hashes.count == (Int((bytes - 1) / Self.blockByteCount) + 1) * 32
        else { throw ResourceValidationError.invalidDescriptor }
        try self.init(byteCount: bytes, checksum: c.decode(ResourceChecksum.self, forKey: .checksum),
            blockChecksums: stride(from: 0, to: hashes.count, by: 32).map {
                try ResourceChecksum(sha256WireBytes: hashes.subdata(in: $0..<($0 + 32)))
            })
        guard try c.decode(ResourceChecksum.self, forKey: .digest) == digest
        else { throw ResourceValidationError.invalidDescriptor }
    }
}

/// Feed only bytes from the same stream used for full-object verification.
/// Hashes are independent of transport chunk boundaries and multipart layout.
public struct ResourceBlockHasher {
    private var hash = SHA256()
    private var byteCount: Int64 = 0
    private var hashes: [ResourceChecksum] = []

    public init() {}

    public mutating func update(_ data: Data) throws {
        guard Int64(data.count) <= ResourceBlockManifest.maximumByteCount - byteCount
        else { throw ResourceValidationError.invalidDescriptor }
        var start = data.startIndex
        let width = ResourceBlockManifest.blockByteCount
        while start < data.endIndex {
            let end = min(data.endIndex, start + Int(width - byteCount % width))
            hash.update(data: data[start..<end])
            byteCount += Int64(end - start)
            if byteCount % width == 0 {
                hashes.append(try .init(sha256WireBytes: Data(hash.finalize())))
                hash = SHA256()
            }
            start = end
        }
    }

    public func manifest(verifiedChecksum: ResourceChecksum) throws -> ResourceBlockManifest {
        var checksums = hashes
        if byteCount % ResourceBlockManifest.blockByteCount != 0 {
            checksums.append(try .init(sha256WireBytes: Data(hash.finalize())))
        }
        return try .init(byteCount: byteCount, checksum: verifiedChecksum, blockChecksums: checksums)
    }
}
