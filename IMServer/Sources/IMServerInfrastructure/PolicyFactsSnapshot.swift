import Foundation
import IMActorContracts
import IMServerApplication

/// Committed policy data. Versions advance with facts in the same transaction;
/// ownership leases are deliberately absent from this read model.
package struct PolicyFactsSnapshot: Equatable, Sendable {
    package let scope: PolicyAuthorizationScope
    package let version: Int64
    package let facts: PolicyOwnerFacts

    package init(scope: PolicyAuthorizationScope, version: Int64, facts: PolicyOwnerFacts) throws {
        guard scope.isValid, version > 0 else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        switch (scope, facts) {
        case (.account(let user), .account(let account)) where user == account.userID: break
        case (.stranger(let user), .stranger(let setting)) where user == setting.userID: break
        case (.pair, .pair): break
        default: throw PolicyAuthorizationLifecycleError.invalidTarget
        }
        self.scope = scope.canonical; self.version = version; self.facts = facts
    }
    package init(wire: PolicySnapshotWire) throws {
        try self.init(scope: wire.scope.policyScope, version: wire.version,
            facts: wire.facts)
    }
    package var wire: PolicySnapshotWire {
        get throws { try .init(scope: scope.policyWire, version: version, facts: facts) }
    }
}
