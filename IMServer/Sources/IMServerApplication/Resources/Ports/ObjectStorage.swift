import IMCore
import Foundation

/// Physical identities stay server-side. Changing a default binding never changes this value.
public struct StorageBinding: Hashable, Codable, Sendable {
    public let id: String
    public let configurationRevision: Int
    public init(id: String, configurationRevision: Int) throws {
        guard !id.isEmpty, id.utf8.count <= 128, configurationRevision > 0 else { throw ResourceProviderError.configurationInvalid }
        self.id = id; self.configurationRevision = configurationRevision
    }
    private enum CodingKeys: String, CodingKey { case id, configurationRevision }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: values.decode(String.self, forKey: .id),
                      configurationRevision: values.decode(Int.self, forKey: .configurationRevision))
    }
}

public struct StoredObjectReference: Hashable, Codable, Sendable {
    public let placementID: UUID
    public let binding: StorageBinding
    public let formatVersion: Int
    public let handle: Data
    public init(placementID: UUID, binding: StorageBinding, formatVersion: Int = 1, handle: Data) throws {
        guard formatVersion > 0, !handle.isEmpty, handle.count <= 4096 else { throw ResourceProviderError.configurationInvalid }
        self.placementID = placementID; self.binding = binding; self.formatVersion = formatVersion; self.handle = handle
    }
    private enum CodingKeys: String, CodingKey { case placementID, binding, formatVersion, handle }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(placementID: values.decode(UUID.self, forKey: .placementID),
                      binding: values.decode(StorageBinding.self, forKey: .binding),
                      formatVersion: values.decode(Int.self, forKey: .formatVersion),
                      handle: values.decode(Data.self, forKey: .handle))
    }
}

public struct StoredObjectFacts: Equatable, Sendable {
    public let reference: StoredObjectReference
    public let byteCount: Int64
    public let sha256: Data
    public let blockManifest: ResourceBlockManifest?
    public init(reference: StoredObjectReference, byteCount: Int64, sha256: Data,
                blockManifest: ResourceBlockManifest? = nil) throws {
        guard byteCount > 0, sha256.count == 32 else { throw ResourceProviderError.integrityMismatch }
        if let blockManifest {
            guard blockManifest.byteCount == byteCount, try blockManifest.checksum.sha256WireBytes() == sha256
            else { throw ResourceProviderError.integrityMismatch }
        }
        self.blockManifest = blockManifest
        self.reference = reference; self.byteCount = byteCount; self.sha256 = sha256
    }

    /// HEAD and storage inspection prove object identity without returning the
    /// optional index computed by the stream verifier.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.reference == rhs.reference && lhs.byteCount == rhs.byteCount && lhs.sha256 == rhs.sha256
    }
}

public enum ResourceProviderError: Error, Equatable, Sendable {
    case notFound, preconditionFailed, integrityMismatch, unsupportedCapability
    case throttled(retryAfter: TimeInterval), temporarilyUnavailable, configurationInvalid, operationOutcomeUnknown
}

/// A pull stream: each read awaits the consumer, bounds memory and propagates cancellation.
public struct ResourceByteStream: Sendable {
    private let nextChunk: @Sendable () async throws -> Data?
    public init(next: @escaping @Sendable () async throws -> Data?) { nextChunk = next }
    public func next() async throws -> Data? {
        try Task.checkCancellation()
        let chunk = try await nextChunk()
        guard chunk == nil || chunk!.count <= 65_536 else { throw ResourceProviderError.integrityMismatch }
        return chunk
    }
}

public protocol ObjectStorage: Sendable {
    var binding: StorageBinding { get }
    func inspect(_ reference: StoredObjectReference) async throws -> StoredObjectFacts
    func read(_ reference: StoredObjectReference) async throws -> ResourceByteStream
    /// Destination identity is allocated and persisted before invoking this operation.
    func write(_ reference: StoredObjectReference, byteCount: Int64, sha256: Data, bytes: ResourceByteStream) async throws -> StoredObjectFacts
    /// Idempotent and restricted to the exact immutable identity.
    func delete(_ reference: StoredObjectReference) async throws
}

/// Opens an immutable version and seeks to the requested interval without
/// rehashing the prefix. The recipient verifies the final assembled file.
public protocol RangeDownloadStorage: ObjectStorage {}

public protocol RangeReadableStorage: RangeDownloadStorage {
    func read(_ facts: StoredObjectFacts, range: Range<Int64>) async throws -> ResourceByteStream
}

public struct ResourceStorageRegistry: Sendable {
    private let storages: [StorageBinding: any ObjectStorage]
    public let defaultBinding: StorageBinding
    public init(storages: [any ObjectStorage], defaultBinding: StorageBinding) throws {
        var values: [StorageBinding: any ObjectStorage] = [:]
        for storage in storages {
            guard values.updateValue(storage, forKey: storage.binding) == nil else { throw ResourceProviderError.configurationInvalid }
        }
        guard values[defaultBinding] != nil else { throw ResourceProviderError.configurationInvalid }
        self.storages = values; self.defaultBinding = defaultBinding
    }
    public func storage(for binding: StorageBinding) throws -> any ObjectStorage {
        guard let storage = storages[binding] else { throw ResourceProviderError.configurationInvalid }
        return storage
    }
    public func verifyReferencedBindings(_ bindings: Set<StorageBinding>) throws {
        for binding in bindings { _ = try storage(for: binding) }
    }
}

/// An independent immutable destination, copied within a single binding.
public protocol NativeObjectCopying: ObjectStorage {
    func copy(_ source: StoredObjectFacts, to destination: StoredObjectReference) async throws -> StoredObjectFacts
}

public extension ResourceStorageRegistry {
    /// Catalog facts have already been admitted. Require a new destination
    /// identity and use provider-side copy within the same immutable binding.
    func copyVerified(_ source: StoredObjectFacts, to destination: StoredObjectReference) async throws -> StoredObjectFacts {
        guard source.reference != destination else { throw ResourceProviderError.integrityMismatch }
        let origin = try storage(for: source.reference.binding)
        let copy: StoredObjectFacts
        if source.reference.binding == destination.binding, let native = origin as? any NativeObjectCopying {
            copy = try await native.copy(source, to: destination)
        } else {
            guard try await origin.inspect(source.reference) == source else { throw ResourceProviderError.integrityMismatch }
            let bytes = try await origin.read(source.reference)
            copy = try await storage(for: destination.binding).write(destination,
                byteCount: source.byteCount, sha256: source.sha256, bytes: bytes)
        }
        guard copy.reference == destination, copy.byteCount == source.byteCount, copy.sha256 == source.sha256
        else { throw ResourceProviderError.integrityMismatch }
        return copy
    }
}
