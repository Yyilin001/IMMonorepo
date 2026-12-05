import Foundation

public enum ResourceTimedMediaKind: String, Codable, Sendable { case audio, video }

/// Metadata measured from the immutable original, never accepted from an upload request.
public struct ResourceTimedMediaMetadata: Codable, Equatable, Sendable {
    public static let maximumDurationMilliseconds: Int64 = 31 * 24 * 60 * 60 * 1_000
    public let kind: ResourceTimedMediaKind
    public let durationMilliseconds: Int64
    public let dimensions: ResourceImageDimensions?
    public init(kind: ResourceTimedMediaKind, durationMilliseconds: Int64, dimensions: ResourceImageDimensions?) throws {
        guard durationMilliseconds > 0, durationMilliseconds <= Self.maximumDurationMilliseconds,
              (kind == .video) == (dimensions != nil) else { throw ResourceTransformError.contentRejected }
        self.kind = kind; self.durationMilliseconds = durationMilliseconds; self.dimensions = dimensions
    }
    private enum CodingKeys: CodingKey { case kind, durationMilliseconds, dimensions }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(kind: values.decode(ResourceTimedMediaKind.self, forKey: .kind),
            durationMilliseconds: values.decode(Int64.self, forKey: .durationMilliseconds),
            dimensions: values.decodeIfPresent(ResourceImageDimensions.self, forKey: .dimensions))
    }
}
public protocol ResourceMediaProbing: Sendable {
    func probe(_ input: StoredObjectFacts, contentType: String, storage: any ObjectStorage) async throws -> ResourceTimedMediaMetadata
}
