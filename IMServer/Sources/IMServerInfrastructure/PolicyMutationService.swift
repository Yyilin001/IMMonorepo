import Foundation
import IMActorCluster
import IMActorContracts
import IMServerApplication

package protocol PolicyMutationExecuting: Sendable {
    func changeExecution(_ mutation: DurablePolicyMutation) async throws -> (result: PolicyMutationResult, replayed: Bool)
}
extension PolicyMutationExecuting {
    package func change(_ mutation: DurablePolicyMutation) async throws -> PolicyMutationResult {
        try await changeExecution(mutation).result
    }
}
extension PostgresPolicyOwnerDirectory: PolicyMutationExecuting {}

/// Only privileged, authenticated server ingress may submit these commands.
/// Existing domain checks run inside the owner's final atomic transaction.
package struct PolicyMutationService: PolicyMutationServing {
    private let owners: PostgresPolicyOwnerDirectory
    private let endpoint: String
    package init(owners: PostgresPolicyOwnerDirectory, endpoint: String) {
        precondition(!endpoint.isEmpty && endpoint.utf8.count <= 512)
        self.owners = owners; self.endpoint = endpoint
    }
    package func pressure(endpoint: String) async throws -> PolicyDirectoryPressure {
        guard endpoint == self.endpoint else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        let state = await owners.pressure()
        return .init(closed: state.closed, owners: state.owners, inFlight: state.roots)
    }
    package func mutatePolicy(_ request: PolicyMutationWire, deadline: ContinuousClock.Instant) async throws -> PolicyMutationReceiptWire {
        guard request.endpoint == endpoint else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        let mutation = try DurablePolicyMutation(wire: request.command)
        try mutation.validate()
        guard try mutation.scope.key == request.scope.key, mutation.operationKey == request.operationKey,
              try mutation.fingerprint == request.fingerprint else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        let execution: (result: PolicyMutationResult, replayed: Bool)
        do { execution = try await owners.changeExecution(mutation) }
        catch PolicyAuthorizationLifecycleError.identityConflict { throw PolicyMutationServiceError.identityConflict }
        // A late reply cannot turn an unknown caller outcome into an ACK. The
        // durable operation remains replayable with its original identity.
        guard deadline > .now else { throw RoomCallFailure.outcomeUnknown }
        return try .init(scope: request.scope, operationKey: request.operationKey, fingerprint: request.fingerprint,
            receipt: execution.result, replayed: execution.replayed)
    }
}

package struct PostgresRemotePolicyMutations: PolicyMutationExecuting {
    private let client: RoomClusterClient
    private let resolve: @Sendable (String) async throws -> PostgresRemotePolicyOwners.Route
    private let timeout: Duration
    package init(client: RoomClusterClient, timeout: Duration = .seconds(5),
        resolve: @escaping @Sendable (String) async throws -> PostgresRemotePolicyOwners.Route) {
        precondition(timeout > .zero && timeout <= .seconds(60))
        self.client = client; self.timeout = timeout; self.resolve = resolve
    }
    package func changeExecution(_ mutation: DurablePolicyMutation) async throws -> (result: PolicyMutationResult, replayed: Bool) {
        try mutation.validate()
        let deadline = ContinuousClock.now + timeout
        let route = try await resolve(mutation.scope.key)
        let request = try PolicyMutationWire(endpoint: route.endpoint, scope: mutation.scope.policyWire,
            operationKey: mutation.operationKey, fingerprint: mutation.fingerprint, command: mutation.wire)
        let receipt: PolicyMutationReceiptWire
        do { receipt = try await client.mutatePolicy(request, on: route.host, deadline: deadline) }
        catch PolicyMutationServiceError.identityConflict { throw PolicyAuthorizationLifecycleError.identityConflict }
        let result = receipt.receipt
        switch (mutation, result) {
        case (.social, .social), (.strangerPreference, .preference), (.disable, .disable): break
        default: throw PolicyAuthorizationLifecycleError.corruptPersistence
        }
        return (result, receipt.replayed)
    }
}
