import Foundation
import IMActorCluster
import IMActorContracts
import IMServerApplication

/// Serves the node's assigned canonical scopes. Placement is supplied to the
/// directory; the durable journal remains the final epoch/version authority.
package struct PolicyOwnershipService: PolicyOwnershipServing {
    private let owners: PostgresPolicyOwnerDirectory
    private let cache: NodePolicyStateCache?
    private let endpoint: String
    package init(owners: PostgresPolicyOwnerDirectory, endpoint: String, cache: NodePolicyStateCache? = nil) {
        precondition(!endpoint.isEmpty && endpoint.utf8.count <= 512)
        self.owners = owners; self.endpoint = endpoint; self.cache = cache
    }
    package func policySnapshots(_ request: PolicySnapshotRequestWire, deadline: ContinuousClock.Instant) async throws -> PolicySnapshotBatchWire {
        guard request.endpoint == endpoint else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        return try await RoomSQLDeadline.withDeadline(deadline) {
            let scopes = request.scopes.map(\.policyScope)
            let session = try await owners.registrationSession(scopes: scopes, subscriber: request.subscriber, interestRevision: request.interestRevision)
            let states = try await owners.registrationSnapshots(scopes: scopes, requestedAt: .now)
            try await owners.confirmRegistration(session, scopes: scopes, interestRevision: request.interestRevision)
            guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            return try .init(session: session, snapshots: states.map { try $0.wire }, interestRevision: request.interestRevision)
        }
    }
    package func releasePolicyInterests(_ request: PolicyInterestReleaseWire, deadline: ContinuousClock.Instant) async throws {
        guard request.endpoint == endpoint else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        try await owners.releaseInterests(request)
    }
    package func updatePolicySnapshot(_ request: PolicySnapshotUpdateWire, deadline: ContinuousClock.Instant) async throws {
        guard request.endpoint == endpoint, let cache else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        try await cache.applyControl(request)
    }

}

extension PolicyScopeWire {
    var policyScope: PolicyAuthorizationScope {
        switch kind { case .account: .account(first); case .stranger: .stranger(first); case .pair: .pair(first, second!) }
    }
}
extension PolicyAuthorizationScope {
    var policyWire: PolicyScopeWire {
        get throws {
            switch self {
            case .stranger(let user): .init(stranger: user)
            case .account(let user): .init(account: user)
            case .pair(let first, let second): try .init(pair: first, second)
            }
        }
    }
}
