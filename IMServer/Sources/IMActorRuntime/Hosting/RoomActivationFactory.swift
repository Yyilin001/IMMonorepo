import Foundation
import IMActorContracts

/// 一个执行器只对应一个激活令牌。工厂创建尚未恢复的执行器，
/// 使宿主在恢复中途失败时能够关闭它。
public struct RoomActivationExecutor<Request: Sendable, Response: Sendable>: Sendable {
    public let restore: @Sendable (RoomActivationRestorationContext) async throws -> Void
    public let execute: RoomTurnLane<Request, Response>.Execute
    public let invalidateReservation: @Sendable (RoomReservation) async -> Void
    /// A live, lifecycle-bound delivery reference keeps a quiet room active.
    /// Explicit drain and authority loss bypass this idle-only check.
    public let hasLiveSubscriptions: (@Sendable () async -> Bool)?
    public let close: @Sendable () async -> Void

    public init(
        restore: @escaping @Sendable (RoomActivationRestorationContext) async throws -> Void,
        execute: @escaping RoomTurnLane<Request, Response>.Execute,
        invalidateReservation: @escaping @Sendable (RoomReservation) async -> Void,
        hasLiveSubscriptions: (@Sendable () async -> Bool)? = nil,
        close: @escaping @Sendable () async -> Void
    ) {
        self.restore = restore
        self.execute = execute
        self.invalidateReservation = invalidateReservation
        self.hasLiveSubscriptions = hasLiveSubscriptions
        self.close = close
    }
}

public struct RoomActivationFactory<Request: Sendable, Response: Sendable>: Sendable {
    public let make: @Sendable (RoomActivationToken) -> RoomActivationExecutor<Request, Response>
    public let recoveryBatch: (@Sendable ([RoomRecoveryBatchCallItem]) async -> RoomTransactionCompletion<[RoomRecoveryBatchCallOutcome]>)?
    /// A pure room-log pull uses a lifecycle pin and the original command byte
    /// budget, without entering the write lane. The Host restricts this callback
    /// to the concrete `.roomLog(.pull)` request; all mutations retain the lane.
    public let pureRoomLogPull: (@Sendable (RoomActivationToken, Request, ContinuousClock.Instant) async -> RoomTransactionCompletion<Response>)?
    /// Renewal observes the existing authorization cut. It pins the activation
    /// and uses its trusted deadline without queueing behind message writes.
    /// Subscribe, reset, activation and revocation still enter the room lane.

    public init(recoveryBatch: (@Sendable ([RoomRecoveryBatchCallItem]) async -> RoomTransactionCompletion<[RoomRecoveryBatchCallOutcome]>)? = nil,
                pureRoomLogPull: (@Sendable (RoomActivationToken, Request, ContinuousClock.Instant) async -> RoomTransactionCompletion<Response>)? = nil,
                make: @escaping @Sendable (RoomActivationToken) -> RoomActivationExecutor<Request, Response>) {
        self.make = make
        self.recoveryBatch = recoveryBatch
        self.pureRoomLogPull = pureRoomLogPull
    }
}
