import Foundation
import IMServerApplication

/// Exact PostgreSQL timestamp text avoids rounding a keyset cursor through Date.
package struct PolicyJournalCursor: Decodable, Sendable {
    let createdAt: String
    let operationKey: String
}
package struct ScannedPolicyChange: Sendable {
    let change: PolicyAuthorizationChange
    let cursor: PolicyJournalCursor
}
package struct PolicyChangeScanPage: Sendable {
    let entries: [ScannedPolicyChange]
    let hasMore: Bool
}
package struct PolicyCommitNotification: Equatable, Sendable {
    package let operationKey: String
    package let scopeKey: String
    package let revision: Int64
}
package struct ScannedPolicyPublication: Sendable {
    let notification: PolicyCommitNotification
    let cursor: PolicyJournalCursor
}
package struct PolicyPublicationScanPage: Sendable {
    let entries: [ScannedPolicyPublication]
    let hasMore: Bool
}
package struct PolicyRecoveryReport: Sendable {
    package let scanned: Int
    package let attempted: Int
    package let completed: Int
    package let failed: Int
    package let exhausted: Bool
}
