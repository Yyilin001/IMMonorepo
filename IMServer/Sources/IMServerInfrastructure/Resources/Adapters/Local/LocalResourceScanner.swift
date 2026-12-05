import IMServerApplication
import IMServerContracts
import Foundation

/// Test fixture only. A real malware scanner must pass deployment acceptance separately.
public struct LocalResourceScanner: ResourceScanner {
    public init() {}
    public func scan(_ input: StoredObjectFacts, storage: any ObjectStorage) async throws -> ResourceScanReceipt {
        try Task.checkCancellation()
        let facts = try await storage.inspect(input.reference)
        guard facts == input else { throw ResourceProviderError.integrityMismatch }
        let stream = try await storage.read(input.reference)
        let marker = Data("EICAR-STANDARD-ANTIVIRUS-TEST-FILE".utf8)
        var tail = Data()
        var result = MediaScanResult.passed
        while let chunk = try await stream.next() {
            try Task.checkCancellation()
            tail.append(chunk)
            if tail.range(of: marker) != nil { result = .failed }
            tail = Data(tail.suffix(marker.count - 1))
        }
        return try .init(input: input, policyVersion: "local-fixture-v1", engineVersion: "eicar-fixture-v1", result: result)
    }
}
