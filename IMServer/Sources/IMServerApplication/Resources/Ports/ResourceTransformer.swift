import Foundation
import IMCore

public enum ResourceRecipe: String, Codable, Sendable { case avatar, preview }
/// The input cannot be decoded or exceeds the fixed image processing policy.
/// Infrastructure failures continue to use provider errors and remain retryable.
public enum ResourceTransformError: Error, Equatable, Sendable { case contentRejected }
/// Dimensions measured by the isolated decoder from the verified original bytes.
public struct ResourceImageDimensions: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public init(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= 16_384, height <= 16_384,
              Int64(width) * Int64(height) <= 40_000_000 else { throw ResourceTransformError.contentRejected }
        self.width = width; self.height = height
    }
    /// Compare a declaration with the existing decoder result. Never promote
    /// client-provided values to verified facts or trigger a second decode.
    public func validate(clientDimensions: ResourcePixelDimensions?) throws {
        guard clientDimensions.map({ $0.width == width && $0.height == height }) ?? true
        else { throw ResourceTransformError.contentRejected }
    }
    private enum CodingKeys: CodingKey { case width, height }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(width: values.decode(Int.self, forKey: .width), height: values.decode(Int.self, forKey: .height))
    }
}
public struct ResourceTransformOutput: Sendable {
    public let size: Int
    public let facts: StoredObjectFacts
    public let sourceDimensions: ResourceImageDimensions
    public init(size: Int, facts: StoredObjectFacts, sourceDimensions: ResourceImageDimensions) throws {
        guard size > 0 else { throw ResourceProviderError.configurationInvalid }
        self.size = size; self.facts = facts; self.sourceDimensions = sourceDimensions
    }
}
public protocol ResourceTransformer: Sendable {
    /// Outputs are fixed, preallocated durable intents. Recipes are server policy, never arbitrary commands.
    func transform(input: StoredObjectFacts, recipe: ResourceRecipe,
                   outputs: [Int: StoredObjectReference], registry: ResourceStorageRegistry) async throws -> [ResourceTransformOutput]
}
