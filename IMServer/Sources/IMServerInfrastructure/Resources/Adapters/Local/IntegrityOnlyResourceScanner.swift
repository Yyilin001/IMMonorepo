import Crypto
import Foundation
import IMServerApplication
import IMServerContracts

/// An explicit deployment policy: verify the exact stored bytes, without antivirus inspection.
public struct IntegrityOnlyResourceScanner: ResourceScanner {
    private let maximumBytes: Int64
    public init(maximumBytes: Int64) { self.maximumBytes = maximumBytes }

    public func scan(_ input: StoredObjectFacts, storage: any ObjectStorage) async throws -> ResourceScanReceipt {
        try Task.checkCancellation()
        guard input.byteCount > 0, input.byteCount <= maximumBytes,
              try await storage.inspect(input.reference) == input else { throw ResourceProviderError.integrityMismatch }
        // OSS originals are published only after SHA-256 verification. Directly
        // uploaded previews are checked independently by ResourceVariantProcessor.
        // Local inspect() already hashes the pinned file. ClamAV has its own scan path.
        if storage is OSSObjectStorage || storage is LocalResourceStorage {
            return try .init(input: input, policyVersion: "integrity-only-v1", engineVersion: "antivirus-disabled", result: .passed)
        }
        let stream = try await storage.read(input.reference)
        var hash = SHA256()
        var remaining = input.byteCount
        let deadline = ContinuousClock.now + .seconds(120)
        while let chunk = try await stream.next() {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ResourceProviderError.temporarilyUnavailable }
            guard chunk.count <= remaining else { throw ResourceProviderError.integrityMismatch }
            remaining -= Int64(chunk.count)
            hash.update(data: chunk)
        }
        guard remaining == 0, Data(hash.finalize()) == input.sha256 else { throw ResourceProviderError.integrityMismatch }
        return try .init(input: input, policyVersion: "integrity-only-v1", engineVersion: "antivirus-disabled", result: .passed)
    }
}
