import Crypto
import Foundation

/// Both variants are produced and decoded by the sending client. The wire
/// contract checks bounded JPEG framing, never decodes pixels or asserts that
/// the preview proves the original file's content or dimensions.
public struct ResourceClientPreviews: Equatable, Codable, Sendable {
    public static let maximumThumbnailBytes = 64 * 1024
    public static let maximumPosterBytes = 256 * 1024
    public let thumbnailJPEG: Data
    public let posterJPEG: Data
    public let thumbnailDimensions: ResourcePixelDimensions
    public let posterDimensions: ResourcePixelDimensions

    public init(thumbnailJPEG: Data, posterJPEG: Data) throws {
        guard thumbnailJPEG.count <= Self.maximumThumbnailBytes,
              posterJPEG.count <= Self.maximumPosterBytes,
              let thumbnail = Self.frame(in: thumbnailJPEG, limit: 320),
              let poster = Self.frame(in: posterJPEG, limit: 1280),
              thumbnail.width <= poster.width, thumbnail.height <= poster.height,
              Self.matchesAspect(thumbnail, of: poster) else {
            throw ResourceValidationError.invalidUploadRequest
        }
        self.thumbnailJPEG = thumbnailJPEG
        self.posterJPEG = posterJPEG
        thumbnailDimensions = thumbnail
        posterDimensions = poster
    }

    public var isAvatar: Bool {
        thumbnailDimensions.width == 128 && thumbnailDimensions.height == 128 &&
            posterDimensions.width == 256 && posterDimensions.height == 256
    }

    /// Validate each rendition independently so a bad poster does not invalidate the thumbnail.
    public static func accepts(_ bytes: Data, size: Int, original: ResourcePixelDimensions) -> Bool {
        let isSmall = size == 128 || size == 320
        guard bytes.count <= (isSmall ? maximumThumbnailBytes : maximumPosterBytes),
              let dimensions = frame(in: bytes, limit: size) else { return false }
        switch size {
        case 128, 256:
            return original.width == 256 && original.height == 256 &&
                dimensions.width == size && dimensions.height == size
        case 320, 1280:
            let originalEdge = max(original.width, original.height)
            let edge = max(dimensions.width, dimensions.height)
            return edge <= originalEdge && (size == 320 || originalEdge <= 320 || edge > 320) &&
                matchesAspect(dimensions, of: original)
        default: return false
        }
    }

    public func matches(_ original: ResourcePixelDimensions) -> Bool {
        let originalEdge = max(original.width, original.height)
        let thumbnailEdge = max(thumbnailDimensions.width, thumbnailDimensions.height)
        let posterEdge = max(posterDimensions.width, posterDimensions.height)
        return posterEdge <= originalEdge && (originalEdge <= 320 || posterEdge > 320)
            && thumbnailEdge <= min(320, originalEdge)
            && Self.matchesAspect(posterDimensions, of: original)
            && Self.matchesAspect(thumbnailDimensions, of: original)
    }

    private static func matchesAspect(_ scaled: ResourcePixelDimensions, of source: ResourcePixelDimensions) -> Bool {
        // Allow rounding to whole pixels, including even video frame sizes.
        abs(scaled.width * source.height - scaled.height * source.width) <= 2 * max(source.width, source.height)
    }

    private enum CodingKeys: String, CodingKey { case thumbnailJPEG, posterJPEG }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(thumbnailJPEG: values.decode(Data.self, forKey: .thumbnailJPEG),
                      posterJPEG: values.decode(Data.self, forKey: .posterJPEG))
    }

    /// Read only the marker segments before the first scan. Neither a JPEG
    /// prefix nor an unbounded image header is sufficient for admission.
    private static func frame(in data: Data, limit: Int) -> ResourcePixelDimensions? {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> ResourcePixelDimensions? in
            let end = bytes.count - 2
            guard end >= 10, bytes[0] == 0xff, bytes[1] == 0xd8,
                  bytes[end] == 0xff, bytes[end + 1] == 0xd9 else { return nil }
            func word(_ offset: Int) -> Int { Int(bytes[offset]) * 256 + Int(bytes[offset + 1]) }
            var position = 2
            var dimensions: ResourcePixelDimensions?
            var quantization = false, huffman = false
            for _ in 0..<64 {
                guard position + 4 <= end, bytes[position] == 0xff else { return nil }
                let marker = bytes[position + 1]
                position += 2
                let length = word(position)
                guard length >= 2, position + length <= end else { return nil }
                switch marker {
                case 0xc0, 0xc1, 0xc2:
                    guard dimensions == nil, length >= 11, bytes[position + 2] == 8,
                          [1, 3].contains(bytes[position + 7]), length == 8 + 3 * Int(bytes[position + 7]) else { return nil }
                    let height = word(position + 3), width = word(position + 5)
                    guard width <= limit, height <= limit else { return nil }
                    dimensions = try? .init(width: width, height: height)
                    guard dimensions != nil else { return nil }
                case 0xdb:
                    guard length >= 67 else { return nil }
                    quantization = true
                case 0xc4:
                    guard length >= 20 else { return nil }
                    huffman = true
                case 0xda:
                    guard quantization, huffman, length >= 8, length == 6 + 2 * Int(bytes[position + 2]),
                          position + length < end else { return nil }
                    return dimensions
                case 0xe0...0xef, 0xfe, 0xdd: break
                default: return nil
                }
                position += length
            }
            return nil
        }
    }
}

/// The durable upload identity contains only the two immutable byte commitments.
public struct ResourcePreviewManifest: Equatable, Codable, Sendable {
    public struct Part: Equatable, Codable, Sendable {
        public let byteCount: Int64
        public let checksum: ResourceChecksum

        fileprivate init(_ bytes: Data) throws {
            byteCount = Int64(bytes.count)
            checksum = try ResourceChecksum(sha256WireBytes: Data(SHA256.hash(data: bytes)))
        }
    }

    public let thumbnail: Part
    public let poster: Part

    public init(_ previews: ResourceClientPreviews) throws {
        thumbnail = try Part(previews.thumbnailJPEG)
        poster = try Part(previews.posterJPEG)
    }

    private enum CodingKeys: CodingKey { case thumbnail, poster }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        thumbnail = try values.decode(Part.self, forKey: .thumbnail)
        poster = try values.decode(Part.self, forKey: .poster)
        guard (1...Int64(ResourceClientPreviews.maximumThumbnailBytes)).contains(thumbnail.byteCount),
              (1...Int64(ResourceClientPreviews.maximumPosterBytes)).contains(poster.byteCount)
        else { throw ResourceValidationError.invalidUploadRequest }
    }
}

/// The declaration binds both slots to the immutable original, while each
/// submission carries at most one JPEG or one request for confirmation.
public enum ResourcePreviewSlot: String, Codable, CaseIterable, Sendable {
    case thumbnail, poster

    public var maximumBytes: Int {
        self == .thumbnail ? ResourceClientPreviews.maximumThumbnailBytes : ResourceClientPreviews.maximumPosterBytes
    }
}

extension ResourceClientPreviews {
    public subscript(slot: ResourcePreviewSlot) -> Data {
        slot == .thumbnail ? thumbnailJPEG : posterJPEG
    }
}

extension ResourcePreviewManifest {
    public subscript(slot: ResourcePreviewSlot) -> Part {
        slot == .thumbnail ? thumbnail : poster
    }
}

public struct ResourcePreviewSubmission: Codable, Sendable {
    public let locator: ResourceUploadLocator
    public let generation: Int64
    public let slot: ResourcePreviewSlot
    public let bytes: Data?
    public let confirm: Bool

    public init(session: ResourceUploadSession, slot: ResourcePreviewSlot, bytes: Data? = nil, confirm: Bool = false) {
        self.locator = session.locator
        self.generation = session.generation
        self.slot = slot
        self.bytes = bytes
        self.confirm = confirm
    }

    private enum CodingKeys: String, CodingKey { case locator, generation, slot, bytes, confirm }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        locator = try values.decode(ResourceUploadLocator.self, forKey: .locator)
        generation = try values.decode(Int64.self, forKey: .generation)
        slot = try values.decode(ResourcePreviewSlot.self, forKey: .slot)
        bytes = try values.decodeIfPresent(Data.self, forKey: .bytes)
        confirm = try values.decode(Bool.self, forKey: .confirm)
        guard generation > 0 else { throw ResourceValidationError.invalidUploadRequest }
        if let bytes, confirm || !(1...slot.maximumBytes).contains(bytes.count) {
            throw ResourceValidationError.invalidUploadRequest
        }
    }
}

public enum ResourcePreviewTargets: Codable, Sendable {
    case direct(ResourceTransferPlan)
    case supply
    case stored
}
