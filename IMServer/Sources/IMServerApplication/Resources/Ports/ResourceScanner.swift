import IMServerContracts
import Foundation

public struct ResourceScanReceipt: Sendable {
    public let input: StoredObjectFacts
    public let policyVersion: String
    public let engineVersion: String
    public let result: MediaScanResult
    public init(input: StoredObjectFacts, policyVersion: String, engineVersion: String, result: MediaScanResult) throws {
        guard [policyVersion, engineVersion].allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 128 && $0.utf8.allSatisfy { (33...126).contains($0) }
        }) else { throw ResourceProviderError.configurationInvalid }
        self.input = input; self.policyVersion = policyVersion; self.engineVersion = engineVersion; self.result = result
    }
}
public protocol ResourceScanner: Sendable {
    func scan(_ input: StoredObjectFacts, storage: any ObjectStorage) async throws -> ResourceScanReceipt
}
