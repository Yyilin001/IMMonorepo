import Foundation
import IMActorContracts
import IMServerApplication
import IMServerContracts
import IMServerInfrastructure

/// All control leases use the existing physical loan gates. Observation follows
/// actual settlement, including acquisition and unknown transaction outcomes.
struct GatewayObservedRealtimeLeaseStore: RealtimePartitionLeaseStore {
    let underlying: any RealtimePartitionLeaseStore
    let metrics: ActorRealtimeMetrics

    private func observed<T: Sendable>(_ operation: ActorRealtimeOperation,
        body: @Sendable () async throws -> T) async throws -> T {
        let began = ContinuousClock.now
        do {
            let value = try await DatabaseLoanObservationContext.$source.withValue(.realtimePartitionControl, operation: body)
            metrics.operation(operation, result: .succeeded, elapsed: began.duration(to: .now))
            return value
        } catch {
            metrics.operation(operation, result: .failed, elapsed: began.duration(to: .now))
            throw error
        }
    }
    func claim(partitionIDs: [Int], identity: GatewayRealtimeIdentity, token: UUID,
               leaseDuration: TimeInterval) async throws -> [RealtimePartitionLease] {
        try await observed(.partitionClaim) {
            try await underlying.claim(partitionIDs: partitionIDs, identity: identity, token: token, leaseDuration: leaseDuration)
        }
    }
    func renew(_ leases: [RealtimePartitionLease], leaseDuration: TimeInterval) async throws -> [RealtimePartitionLease] {
        try await observed(.partitionRenew) { try await underlying.renew(leases, leaseDuration: leaseDuration) }
    }
    func confirm(_ leases: [RealtimePartitionLease]) async throws -> [RealtimePartitionLease] {
        try await observed(.partitionConfirm) { try await underlying.confirm(leases) }
    }
    func release(_ leases: [RealtimePartitionLease]) async throws {
        try await observed(.partitionRelease) { try await underlying.release(leases) }
    }
}
