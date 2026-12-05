import Foundation
import IMActorContracts
import IMCore

/// 协调器的运行时与传输适配器。每次操作都必须遵守单调截止时间；
/// 远程实现只发送剩余时间预算。
public struct RoomReservationOperations: Sendable {
    let reserve: @Sendable (RoomID, UUID, ContinuousClock.Instant) async throws -> RoomReservation
    let markDispatched: @Sendable (RoomReservation, ContinuousClock.Instant) async throws -> Void
    let abort: @Sendable (RoomReservation, ContinuousClock.Instant) async -> Bool
    let finish: @Sendable (RoomReservation, RoomReservationCompletion, ContinuousClock.Instant) async -> Bool

    public init(
        reserve: @escaping @Sendable (RoomID, UUID, ContinuousClock.Instant) async throws -> RoomReservation,
        markDispatched: @escaping @Sendable (RoomReservation, ContinuousClock.Instant) async throws -> Void,
        abort: @escaping @Sendable (RoomReservation, ContinuousClock.Instant) async -> Bool,
        finish: @escaping @Sendable (RoomReservation, RoomReservationCompletion, ContinuousClock.Instant) async -> Bool
    ) {
        self.reserve = reserve
        self.markDispatched = markDispatched
        self.abort = abort
        self.finish = finish
    }
}

/// 每次调用最多持有一对源与目标。按规范顺序获取，
/// 可防止 A->B 与 B->A 形成循环，而不扩大业务原子性范围。
public actor RoomReservationCoordinator {
    private let operations: RoomReservationOperations
    private let configuration: RoomRuntimeConfiguration
    private var inFlight = 0

    public init(operations: RoomReservationOperations, configuration: RoomRuntimeConfiguration) {
        self.operations = operations
        self.configuration = configuration
    }

    public func withReservations<Value: Sendable>(
        source: RoomID,
        target: RoomID,
        deadline: ContinuousClock.Instant,
        execute: @Sendable ([RoomReservation]) async -> RoomTransactionCompletion<Value>
    ) async throws -> Value {
        guard RoomTurnScope.roomID == nil else {
            // 普通轮次绝不能等待另一房间的轮次。
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        guard inFlight < configuration.maximumConcurrentReservations else {
            throw RoomCallFailure.notAccepted(.overloaded)
        }
        try checkBeforeDispatch(deadline)
        inFlight += 1
        defer { inFlight -= 1 }

        let requestID = UUID()
        let rooms = Array(Set([source, target])).sorted()
        var grants: [RoomReservation] = []
        var markingStarted = false
        do {
            for roomID in rooms {
                try checkBeforeDispatch(deadline)
                let grant = try await operations.reserve(roomID, requestID, deadline)
                // 不匹配的响应绝不能成为写入权限。
                guard grant.token.roomID == roomID, grant.requestID == requestID else {
                    // 它可能属于其他调用方的尝试，绝不能释放。
                    // 我方可能已获准的请求会在持有方过期。
                    throw RoomCallFailure.notAccepted(.staleActivation)
                }
                grants.append(grant)
            }
            // 同一数据库中的两个房间可以有不同的所有者纪元；
            // 不同物理所有者则使用既有持久化转发流程。
            guard Set(grants.map { $0.token.owner.shardID }).count == 1 else {
                throw RoomCallFailure.notAccepted(.invalidRequest)
            }
            for grant in grants {
                try checkBeforeDispatch(deadline)
                markingStarted = true
                try await operations.markDispatched(grant, deadline)
            }
            try checkBeforeDispatch(deadline)
        } catch {
            // SQL 尚未执行。即使分发确认丢失，也可将结果确认为已回滚；
            // 未标记的授权可安全中止。
            await abandon(grants, markingStarted: markingStarted)
            if let failure = error as? RoomCallFailure,
               case .notAccepted = failure { throw failure }
            throw RoomCallFailure.notAccepted(.unavailable)
        }

        // 从这里开始，取消和超时必须由实际事务所有者分类。
        // 此闭包不能抛出结果不明的数据库错误。
        let completion = await execute(grants)
        switch completion {
        case .committed(let value):
            await settle(grants, completion: .committed)
            return value
        case .rolledBack(let reason):
            await settle(grants, completion: .rolledBack)
            throw RoomCallFailure.rolledBack(reason)
        case .outcomeUnknown:
            await settle(grants, completion: .outcomeUnknown)
            throw RoomCallFailure.outcomeUnknown
        }
    }

    public func activePairCount() -> Int { inFlight }

    private func checkBeforeDispatch(_ deadline: ContinuousClock.Instant) throws {
        guard !Task.isCancelled else { throw RoomCallFailure.notAccepted(.cancelled) }
        guard ContinuousClock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
    }

    private func cleanupDeadline() -> ContinuousClock.Instant {
        .now + configuration.transactionTimeout.duration
    }

    private func abandon(_ grants: [RoomReservation], markingStarted: Bool) async {
        let operations = operations
        let deadline = cleanupDeadline()
        await withTaskGroup(of: Void.self) { group in
            for grant in grants {
                group.addTask {
                    if markingStarted,
                       await operations.finish(grant, .rolledBack, deadline) { return }
                    _ = await operations.abort(grant, deadline)
                    // 无法联系的持有方会保留屏障，直到纪元安全退役。
                    // 故障绝不授权按本地 TTL 解锁。
                }
            }
        }
    }

    private func settle(_ grants: [RoomReservation], completion: RoomReservationCompletion) async {
        let operations = operations
        let deadline = cleanupDeadline()
        await withTaskGroup(of: Void.self) { group in
            for grant in grants {
                group.addTask { _ = await operations.finish(grant, completion, deadline) }
            }
        }
        // 通知丢失不会改变已知的 SQL 提交结果。
        // 持有方继续关闭，并在有界授权过期时退役。
    }
}

enum RoomTurnScope {
    @TaskLocal static var roomID: RoomID?
}
