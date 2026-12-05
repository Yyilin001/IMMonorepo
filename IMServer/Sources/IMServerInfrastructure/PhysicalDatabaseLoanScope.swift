import Foundation

/// Scheduling authority installed only by the package's real Sync entry.
/// It is distinct from diagnostic loan-source attribution.
package enum PhysicalDatabaseLoanPurpose: Equatable, Sendable { case general, sync }
package enum PhysicalDatabaseLoanScope {
    @TaskLocal package static var purpose: PhysicalDatabaseLoanPurpose = .general
}
