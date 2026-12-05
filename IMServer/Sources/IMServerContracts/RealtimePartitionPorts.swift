import Foundation
import IMActorContracts

/// A confirmed control lease. Remaining time is sampled after acquiring the
/// sorted partition locks. The installer must deduct the entire request time.
public struct RealtimePartitionLease: Equatable, Sendable {
    public let partitionID: Int
    public let identity: GatewayRealtimeIdentity
    public let epoch: Int64
    public let token: UUID
    public let remainingLeaseSeconds: TimeInterval
    public init(partitionID: Int, identity: GatewayRealtimeIdentity, epoch: Int64,
                token: UUID, remainingLeaseSeconds: TimeInterval) {
        self.partitionID = partitionID; self.identity = identity; self.epoch = epoch
        self.token = token; self.remainingLeaseSeconds = remainingLeaseSeconds
    }
}

/// Fixed-size partition control only; no references, topics or per-event reads.
/// A batch contains at most 256 distinct partition IDs and uses ascending lock
/// order, followed by a fresh database clock. Unknown COMMIT cannot install an
/// extended local lease; the same claim token may be confirmed by retrying claim.
public protocol RealtimePartitionLeaseStore: Sendable {
    func claim(partitionIDs: [Int], identity: GatewayRealtimeIdentity, token: UUID,
               leaseDuration: TimeInterval) async throws -> [RealtimePartitionLease]
    func renew(_ leases: [RealtimePartitionLease], leaseDuration: TimeInterval) async throws -> [RealtimePartitionLease]
    func confirm(_ leases: [RealtimePartitionLease]) async throws -> [RealtimePartitionLease]
    func release(_ leases: [RealtimePartitionLease]) async throws
}

/// A local Ready promise, never a socket/client acknowledgement. Consumers
/// recheck this exact generation after awaiting their own scope work.
public struct RealtimeCoverageConfirmation: Sendable {
    public let token: RealtimeShardToken
    public let sessionID: UUID
    public let interestGeneration: Int64
    public let highWatermark: UInt64
    public let deadline: ContinuousClock.Instant
    public init(token: RealtimeShardToken, sessionID: UUID, interestGeneration: Int64,
                highWatermark: UInt64, deadline: ContinuousClock.Instant) {
        self.token = token; self.sessionID = sessionID
        self.interestGeneration = interestGeneration; self.highWatermark = highWatermark; self.deadline = deadline
    }
}
