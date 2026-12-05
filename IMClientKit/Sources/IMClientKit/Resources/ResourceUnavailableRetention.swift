import Foundation
import IMCore

/// A bounded, account-scoped selection. No inaccessible metadata leaves the
/// resource owner. Repeating a committed plan cannot remove newer selections.
public struct ResourceUnavailableRetentionPlan: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let count: Int
    public let hasMore: Bool
    public let expiresAt: Date
    let scope: AccountStorageScope
    let selections: [ResourceRetentionSelection]
}

struct ResourceRetentionSelection: Equatable, Sendable {
    let key: ResourceVariantKey
    let intentID: UUID
}

public struct ResourceUnavailableRetentionResult: Equatable, Sendable {
    public let releasedCount: Int
    public let skippedCount: Int
}
