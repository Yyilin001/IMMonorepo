import Foundation
import IMActorCluster
import IMActorContracts
import IMServerApplication

/// Versioned snapshots load once and receive committed updates from their owners.
package struct PostgresRemotePolicyOwners: Sendable {
    package struct Route: Hashable, Sendable {
        package let host: ActorHostIdentity
        package let endpoint: String
        package init(host: ActorHostIdentity, endpoint: String) {
            precondition(!endpoint.isEmpty && endpoint.utf8.count <= 512)
            self.host = host; self.endpoint = endpoint
        }
    }
    private let clientProvider: @Sendable () async throws -> RoomClusterClient
    private let resolve: @Sendable (String) async throws -> Route
    private let resolveBatch: (@Sendable ([String]) async throws -> [Route])?
    private let timeout: Duration
    private let stateCache: NodePolicyStateCache?
    private let localOwners: PostgresPolicyOwnerDirectory?
    private let subscriber: PolicySnapshotSubscriberWire?
    package init(clientProvider: @escaping @Sendable () async throws -> RoomClusterClient,
        timeout: Duration = .seconds(5), localOwners: PostgresPolicyOwnerDirectory? = nil, stateCache: NodePolicyStateCache? = nil,
        subscriber: PolicySnapshotSubscriberWire? = nil,
        resolveBatch: (@Sendable ([String]) async throws -> [Route])? = nil,
        resolve: @escaping @Sendable (String) async throws -> Route) {
        precondition(timeout > .zero && timeout <= .seconds(60))
        self.resolveBatch = resolveBatch
        self.subscriber = subscriber
        self.clientProvider = clientProvider; self.timeout = timeout; self.resolve = resolve
        self.stateCache = stateCache; self.localOwners = localOwners
    }

    package func cachedSnapshots(scopes: [PolicyAuthorizationScope]) async throws -> [PolicyFactsSnapshot]? {
        if let stateCache { return try stateCache.cachedSnapshots(scopes: scopes, requestedAt: .now) }
        if let localOwners, scopes.allSatisfy({ localOwners.acceptsScope($0.key) }) {
            return try await localOwners.cachedSnapshots(scopes: scopes)
        }
        return nil
    }
    package func registrationSnapshots(scopes: [PolicyAuthorizationScope]) async throws -> [PolicyFactsSnapshot] {
        if let stateCache {
            return try await stateCache.loadSnapshots(scopes: scopes, requestedAt: .now) { try await self.fetchSnapshots(scopes: $0) }
        }
        return try await fetchSnapshots(scopes: scopes)
    }
    private func fetchSnapshots(scopes: [PolicyAuthorizationScope]) async throws -> [PolicyFactsSnapshot] {
        guard !scopes.isEmpty, scopes.count <= 4, scopes.allSatisfy(\.isValid),
              Set(scopes.map(\.canonical)).count == scopes.count else { throw PolicyAuthorizationLifecycleError.invalidRequest }
        let local = scopes.filter { localOwners?.acceptsScope($0.key) == true }
        let remote = scopes.filter { localOwners?.acceptsScope($0.key) != true }
        if remote.isEmpty, let localOwners { return try await localOwners.registrationSnapshots(scopes: local, requestedAt: .now) }
        let deadline = min(ContinuousClock.now + timeout, RoomSQLDeadline.current ?? ContinuousClock.now + timeout)
        let trace = SendPathTrace.current
        let clientStartedAt = ContinuousClock.now
        let client = try await clientProvider()
        trace?.record("policy_client_provider", from: clientStartedAt)
        guard let subscriber else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        var groups: [Route: [PolicyScopeWire]] = [:]
        let routeStartedAt = ContinuousClock.now
        if let resolveBatch {
            let routes = try await resolveBatch(remote.map(\.key))
            guard routes.count == remote.count else { throw PolicyAuthorizationLifecycleError.invalidTarget }
            for (scope, route) in zip(remote, routes) { groups[route, default: []].append(try scope.policyWire) }
        } else {
            for scope in remote { groups[try await resolve(scope.key), default: []].append(try scope.policyWire) }
        }
        trace?.record("policy_route_resolve", from: routeStartedAt)
        return try await withThrowingTaskGroup(of: [PolicyFactsSnapshot].self) { group in
            if !local.isEmpty, let localOwners {
                group.addTask {
                    let startedAt = ContinuousClock.now
                    defer { trace?.record("policy_local_owner_read", from: startedAt) }
                    return try await localOwners.registrationSnapshots(scopes: local, requestedAt: .now)
                }
            }
            for (route, scopes) in groups {
                group.addTask {
                    let startedAt = ContinuousClock.now
                    defer { trace?.record("policy_snapshot_rpc", from: startedAt) }
                    let revision = try await stateCache?.prepareRemoteScopes(scopes.map(\.policyScope), source: route.host, endpoint: route.endpoint) ?? 1
                    let request = try PolicySnapshotRequestWire(endpoint: route.endpoint, scopes: scopes, subscriber: subscriber, interestRevision: revision)
                    let batch = try await client.policySnapshots(request, on: route.host, deadline: deadline)
                    try await stateCache?.installRemoteBatch(batch, source: route.host)
                    return try batch.snapshots.map { try .init(wire: $0) }
                }
            }
            var states: [PolicyFactsSnapshot] = []
            for try await batch in group { states += batch }
            guard states.count == scopes.count, Set(states.map(\.scope)) == Set(scopes.map(\.canonical)) else {
                throw PolicyAuthorizationLifecycleError.invalidTarget
            }
            return states.sorted { $0.scope.key < $1.scope.key }
        }
    }

}
