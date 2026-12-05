@testable import IMServerContracts

/// Runs a controlled database/provider interleaving inside the real worker's
/// outstanding copy call. Byte I/O still uses the actual local copier.
struct ForwardMediaCheckpointCopier: ForwardMediaObjectCopying {
    let base: any ForwardMediaObjectCopying
    let beforeCopy: Bool
    let checkpoint: @Sendable (ForwardMediaImportLease) async throws -> Void

    func copy(_ lease: ForwardMediaImportLease) async throws -> ForwardMediaCopyReceipt {
        if beforeCopy { try await checkpoint(lease) }
        let receipt = try await base.copy(lease)
        if !beforeCopy { try await checkpoint(lease) }
        return receipt
    }
}
