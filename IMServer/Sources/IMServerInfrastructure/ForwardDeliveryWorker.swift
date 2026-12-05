import IMServerApplication
import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

/// 转发投递工作器。
///
/// 每次调用只处理一个有界并发批次；循环与取消由运行时负责，
/// 不产生游离的投递任务，也不会在持有数据库锁时进行远程 I/O。
public struct ForwardDeliveryWorker: Sendable {
    private let store: PostgresForwardDeliveryStore
    private let receipts: PostgresForwardReceiptStore
    private let recordReceipt: @Sendable (ForwardTerminalReceipt, ForwardExport, Date) async throws -> Void
    private let target: any ForwardExportDelivering
    private let leaseDuration: TimeInterval
    private let deliveryTimeout: TimeInterval
    private let pendingDelay: TimeInterval
    private let maximumConcurrency: Int
    private let retryPolicy: DurableRetryPolicy
    private let now: @Sendable () -> Date

    /// 组合投递存储、回执读取、目标边界与源房间命令通道。
    ///
    /// 终态回执经源房间命令（RoomRef）在持有激活租约的房间回合内提交，
    /// 本工作器从不直接写入源端回执。
    ///
    /// - Parameters:
    ///   - store: 投递任务存储。
    ///   - receipts: 源端回执存储，仅用于崩溃恢复时读取已提交回执。
    ///   - target: 目标归属投递实现。
    ///   - sourceCommand: 向源房间提交转发命令的通道。
    ///   - deadline: 每次源房间命令的截止时刻。
    ///   - leaseDuration: 租约时长秒数，需大于零且不超过 3600。
    ///   - deliveryTimeout: 单次投递超时秒数；为 `nil` 时取租约时长的八成。
    ///   - pendingDelay: 目标仍在处理时的延后重试间隔秒数。
    ///   - maximumConcurrency: 单批最大并发数，需落在 `1...1024`。
    ///   - retryPolicy: 失败退避策略。
    ///   - now: 可注入的当前时刻读取函数。
    /// - Throws: 任一参数越界，或超时不小于租约时长时抛出
    ///   ``ForwardDeliveryError/invalidConfiguration``。
    public init(store: PostgresForwardDeliveryStore, receipts: PostgresForwardReceiptStore,
                target: any ForwardExportDelivering,
                sourceCommand: @escaping @Sendable (RoomForwardCommand, ContinuousClock.Instant) async throws -> RoomForwardResult,
                deadline: @escaping @Sendable () -> ContinuousClock.Instant,
                leaseDuration: TimeInterval = 300, deliveryTimeout: TimeInterval? = nil,
                pendingDelay: TimeInterval = 1, maximumConcurrency: Int = 4,
                retryPolicy: DurableRetryPolicy = .standard,
                now: @escaping @Sendable () -> Date = Date.init) throws {
        let timeout = deliveryTimeout ?? leaseDuration * 0.8
        guard leaseDuration.isFinite, leaseDuration > 0, leaseDuration <= 3_600,
              timeout.isFinite, timeout > 0, timeout < leaseDuration,
              pendingDelay.isFinite, pendingDelay > 0, (1...1_024).contains(maximumConcurrency)
        else { throw ForwardDeliveryError.invalidConfiguration }
        self.store = store; self.receipts = receipts; self.target = target
        self.leaseDuration = leaseDuration; self.pendingDelay = pendingDelay
        self.deliveryTimeout = timeout
        self.maximumConcurrency = maximumConcurrency; self.retryPolicy = retryPolicy; self.now = now
        self.recordReceipt = { receipt, export, _ in
            let input = ActorRecordForwardReceiptWire(
                sourceRoomID: .init(uuid: export.intent.sourceRoomID),
                actorUserID: .init(uuid: export.intent.actorUserID),
                exportID: receipt.exportID, payloadDigest: receipt.payloadDigest,
                outcome: .init(domain: receipt.outcome))
            guard case .receiptRecorded = try await sourceCommand(.recordReceipt(input), deadline()) else {
                throw ForwardDeliveryError.receiptMismatch
            }
        }
    }

    /// 认领并投递一批任务。
    ///
    /// - Parameters:
    ///   - sourceShardID: 源逻辑分片标识。
    ///   - limit: 本轮最多处理的任务数，需大于零。
    /// - Returns: 本轮投递统计。
    /// - Throws: 上限非正或认领参数非法时抛出
    ///   ``ForwardDeliveryError/invalidConfiguration``；任务取消时抛出 `CancellationError`。
    public func runOnce(sourceShardID: String, limit: Int) async throws -> ForwardDeliveryReport {
        guard limit > 0 else { throw ForwardDeliveryError.invalidConfiguration }
        try Task.checkCancellation()
        let leases = try await store.claim(sourceShardID: sourceShardID, now: now(), leaseDuration: leaseDuration, limit: min(limit, maximumConcurrency))
        var initial = ForwardDeliveryReport()
        initial.claimed = leases.count
        return try await processClaimedWorkBatch(leases, initial: initial,
            process: { try await deliver($0) }, accumulate: { report, result in
                switch result {
                case .completed: report.completed += 1
                case .deferred: report.deferred += 1
                case .retried: report.retried += 1
                case .paused: report.paused += 1
                case .superseded: report.superseded += 1
                }
            })
    }

    /// 单次投递的处置结果。
    private enum Result: Sendable { case completed, deferred, retried, paused, superseded }

    /// 在超时约束下请求目标投递，并原样保留目标的待处理语义。
    ///
    /// 超时任务与投递任务同组竞速：无论哪一方先结束都会取消另一方。
    ///
    /// - Parameter export: 本次投递的导出。
    /// - Returns: 终态回执；目标仍在处理时返回 `nil`。
    /// - Throws: 超过超时时长抛出 ``ForwardDeliveryError/timedOut``；
    ///   任务组无结果时抛出 ``ForwardDeliveryError/targetUnavailable``。
    private func requestTarget(_ export: ForwardExport) async throws -> ForwardTerminalReceipt? {
        try await withThrowingTaskGroup(of: ForwardTerminalReceipt?.self) { group in
            group.addTask { try await target.deliver(export) }
            group.addTask {
                try await sleep(for: .seconds(deliveryTimeout))
                throw ForwardDeliveryError.timedOut
            }
            defer { group.cancelAll() }
            // 可选结果本身具有语义：只解开组的外层可选值，
            // 保留目标方返回的待处理 nil。
            guard let result = try await group.next() else { throw ForwardDeliveryError.targetUnavailable }
            return result
        }
    }

    /// 投递单个租约并按其结果回写任务状态。
    ///
    /// 先确认租约仍然有效；若源端回执已存在（例如上次崩溃发生在回执提交之后），
    /// 直接完成任务而不再做目标 I/O。目标返回的回执必须与本次导出完全一致。
    ///
    /// - Parameter lease: 本次投递租约。
    /// - Returns: 处置结果。
    /// - Throws: 任务取消时重排租约后继续抛出 `CancellationError`；
    ///   回执与导出不一致时抛出 ``ForwardDeliveryError/receiptMismatch``；
    ///   延后重试时刻不可编码或重试时刻不晚于当前时刻时抛出
    ///   ``ForwardExportError/corruptPersistenceState``。
    private func deliver(_ lease: ForwardDeliveryLease) async throws -> Result {
        do {
            try Task.checkCancellation()
            guard try await store.isCurrent(lease, now: now()) else { return .superseded }
            // 源回执提交后若崩溃，无须目标 I/O 即可恢复。
            if try await receipts.status(exportID: lease.export.intent.exportID) != nil {
                return try await store.complete(lease, now: now()) ? .completed : .superseded
            }
            guard let receipt = try await requestTarget(lease.export) else {
                try Task.checkCancellation()
                let time = now()
                guard let retryAt = postgresFutureTimestamp(now: time, interval: pendingDelay) else {
                    throw ForwardExportError.corruptPersistenceState
                }
                return try await store.reschedule(lease, disposition: .retry(at: retryAt), resetAttempts: true, now: time) ? .deferred : .superseded
            }
            guard receipt.matches(lease.export) else { throw ForwardDeliveryError.receiptMismatch }
            try Task.checkCancellation()
            guard try await store.isCurrent(lease, now: now()) else { return .superseded }
            try await recordReceipt(receipt, lease.export, now())
            return try await store.complete(lease, now: now()) ? .completed : .superseded
        } catch is CancellationError {
            _ = try? await store.reschedule(lease, disposition: .retry(at: now()), resetAttempts: true, now: now())
            throw CancellationError()
        } catch {
            let time = now()
            // mediaPaused 是明确的策略决定，必须保持暂停；
            // 其他失败会分类处理，使暂时性的依赖故障继续重试，
            // 而非等待运维人员介入。
            let disposition: DurableRetryDisposition = error as? ForwardDeliveryError == .mediaPaused
                ? .pause : retryPolicy.disposition(
                    attempt: lease.attempt,
                    claimToken: lease.claimToken,
                    now: time,
                    kind: durableWorkFailureKind(for: error)
                )
            if case .retry(let retryAt) = disposition, !postgresTimestampPrecedes(time, retryAt) {
                throw ForwardExportError.corruptPersistenceState
            }
            guard try await store.reschedule(lease, disposition: disposition, now: time) else { return .superseded }
            if case .pause = disposition { return .paused }
            return .retried
        }
    }
}
