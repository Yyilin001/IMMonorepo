import IMServerApplication
import IMServerContracts
import Foundation
import IMCore

/// 一次媒体扫描的租约。
public struct MediaScanLease: Equatable, Sendable {
    /// 目标媒体标识。
    public let mediaID: MediaID
    /// 本次租约的认领令牌。
    public let claimToken: UUID
    /// 本次是第几次尝试。
    public let attempt: Int

    /// 构造扫描租约。
    ///
    /// - Parameters:
    ///   - mediaID: 目标媒体标识。
    ///   - claimToken: 认领令牌。
    ///   - attempt: 尝试次数，需大于零。
    ///
    /// 尝试次数非正时直接失败，避免重试退避从非法状态开始。
    public init(mediaID: MediaID, claimToken: UUID, attempt: Int = 1) {
        precondition(attempt > 0)
        self.mediaID = mediaID
        self.claimToken = claimToken
        self.attempt = attempt
    }
}

/// 扫描提供方边界。
///
/// 提供方私有的对象身份解析留在该边界之后；聊天工作器只传入不透明媒体标识，
/// 不会收到字节内容、文件名、哈希、缩略图、对象键或提供方凭据。
public protocol MediaScanProvider: Sendable {
    /// 扫描指定媒体。
    ///
    /// - Parameter mediaID: 目标媒体标识。
    /// - Returns: 扫描结论。
    /// - Throws: 提供方失败时抛出。
    func scan(mediaID: MediaID) async throws -> MediaScanResult
}

/// 媒体扫描任务的持久化能力。
public protocol MediaScanStore: Sendable {
    /// 认领一批待扫描媒体。
    ///
    /// - Parameters:
    ///   - now: 本次认领时刻。
    ///   - leaseDuration: 租约时长秒数。
    ///   - limit: 本次最多认领的数量。
    /// - Returns: 认领到的扫描租约。
    /// - Throws: 持久化失败时抛出。
    func claimPending(now: Date, leaseDuration: TimeInterval, limit: Int) async throws -> [MediaScanLease]

    /// Renew only a live claim with the same fencing token.
    func renew(_ lease: MediaScanLease, now: Date, leaseDuration: TimeInterval) async throws -> Bool

    /// 记录扫描结论并推进媒体状态。
    ///
    /// - Parameters:
    ///   - lease: 本次扫描租约。
    ///   - result: 扫描结论。
    ///   - now: 完成时刻。
    /// - Throws: 持久化失败时抛出。
    func complete(_ lease: MediaScanLease, result: MediaScanResult, now: Date) async throws

    /// 按处置结果安排重试或暂停。
    ///
    /// - Parameters:
    ///   - lease: 本次扫描租约。
    ///   - disposition: 下一步处置。
    ///   - now: 记录时刻。
    /// - Throws: 持久化失败时抛出。
    func scheduleRetry(_ lease: MediaScanLease, disposition: DurableRetryDisposition, now: Date) async throws
}

/// 单轮媒体扫描统计。
public struct MediaScanReport: Equatable, Sendable {
    /// 本轮认领数量。
    public let claimedCount: Int
    /// 完成扫描的数量。
    public let completedCount: Int
    /// 安排重试的数量。
    public let releasedCount: Int
    /// 暂停等待运维处理的数量。
    public let pausedCount: Int

    /// 保存扫描统计。
    ///
    /// - Parameters:
    ///   - claimedCount: 认领数量。
    ///   - completedCount: 完成数量。
    ///   - releasedCount: 安排重试数量。
    ///   - pausedCount: 暂停数量，默认零。
    public init(claimedCount: Int, completedCount: Int, releasedCount: Int, pausedCount: Int = 0) {
        self.claimedCount = claimedCount
        self.completedCount = completedCount
        self.releasedCount = releasedCount
        self.pausedCount = pausedCount
    }
}

/// 有界媒体扫描工作器。
///
/// 提供方失败不会让媒体变为可引用：发件箱条目会被重试，而媒体对象保持 `scanning` 状态。
public struct MediaScanWorker: Sendable {
    private let store: any MediaScanStore
    private let provider: any MediaScanProvider
    private let leaseDuration: TimeInterval
    private let retryPolicy: DurableRetryPolicy
    private let maximumConcurrency: Int
    private let now: @Sendable () -> Date

    /// 组合扫描存储、提供方与并发参数。
    ///
    /// - Parameters:
    ///   - store: 扫描任务的持久化存储。
    ///   - provider: 执行扫描的提供方。
    ///   - leaseDuration: 租约时长秒数，需大于零。
    ///   - retryPolicy: 失败退避策略。
    ///   - maximumConcurrency: 并发上限，需大于零。
    ///   - now: 可注入的当前时刻读取函数。
    /// - Throws: 租约时长非正时抛出
    ///   ``MediaScanWorkerError/invalidLeaseDuration``；并发非正时抛出
    ///   ``MediaScanWorkerError/invalidMaximumConcurrency``。
    public init(store: any MediaScanStore, provider: any MediaScanProvider, leaseDuration: TimeInterval = 30, retryPolicy: DurableRetryPolicy = .standard, maximumConcurrency: Int = 4, now: @escaping @Sendable () -> Date = Date.init) throws {
        guard leaseDuration.isFinite, leaseDuration > 0 else { throw MediaScanWorkerError.invalidLeaseDuration }
        guard maximumConcurrency > 0 else { throw MediaScanWorkerError.invalidMaximumConcurrency }
        self.store = store
        self.provider = provider
        self.leaseDuration = leaseDuration
        self.retryPolicy = retryPolicy
        self.maximumConcurrency = maximumConcurrency
        self.now = now
    }

    private func scanWithLease(_ lease: MediaScanLease) async throws -> MediaScanResult {
        let deadline = ContinuousClock.now.advanced(by: .seconds(900))
        return try await withThrowingTaskGroup(of: MediaScanResult.self) { group in
            group.addTask { try await self.provider.scan(mediaID: lease.mediaID) }
            group.addTask {
                while true {
                    try await Task.sleep(for: .seconds(min(self.leaseDuration / 3, 30)))
                    guard ContinuousClock.now < deadline else { throw ResourceProviderError.temporarilyUnavailable }
                    guard try await self.store.renew(lease, now: self.now(), leaseDuration: self.leaseDuration)
                    else { throw MediaScanWorkerError.leaseLost }
                }
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    /// 执行一轮有界扫描。
    ///
    /// 每批按可立即执行的并发上限认领，完成后再取下一批；每轮仍受 limit 限制。
    /// 提供方失败会按重试策略安排重试或暂停，
    /// 任务取消则向上传播并让运行时的正常取消语义接管。
    ///
    /// - Parameter limit: 本轮最多认领的媒体数，需大于零。
    /// - Returns: 本轮扫描统计。
    /// - Throws: 上限非正时抛出 ``MediaScanWorkerError/invalidLimit``；
    ///   任务取消时抛出 `CancellationError`；重试时刻不晚于当前时刻时抛出
    ///   ``RoomWriteStoreError/corruptPersistenceState``。
    public func runOnce(limit: Int) async throws -> MediaScanReport {
        guard limit > 0 else { throw MediaScanWorkerError.invalidLimit }
        var claimedCount = 0
        var outcomes: [MediaWorkOutcome] = []
        while claimedCount < limit {
            try Task.checkCancellation()
            // Do not age leases in this worker's own execution queue.
            let batch = try await store.claimPending(now: now(), leaseDuration: leaseDuration,
                limit: Swift.min(maximumConcurrency, limit - claimedCount))
            guard !batch.isEmpty else { break }
            claimedCount += batch.count
            let batchOutcomes: [MediaWorkOutcome] = try await processClaimedWorkBatch(
                batch, initial: [], process: { lease in
                    do {
                        let result = try await self.scanWithLease(lease)
                        try Task.checkCancellation()
                        try await self.store.complete(lease, result: result, now: self.now())
                        return .completed
                    } catch MediaScanWorkerError.leaseLost {
                        return .released
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        let failureTime = self.now()
                        let disposition = self.retryPolicy.disposition(
                            attempt: lease.attempt,
                            claimToken: lease.claimToken,
                            now: failureTime,
                            kind: durableWorkFailureKind(for: error)
                        )
                        if case .retry(let retryAt) = disposition, !postgresTimestampPrecedes(failureTime, retryAt) {
                            throw RoomWriteStoreError.corruptPersistenceState
                        }
                        try await self.store.scheduleRetry(lease, disposition: disposition, now: failureTime)
                        return disposition.isPause ? .paused : .released
                    }
                }, accumulate: { $0.append($1) })
            outcomes.append(contentsOf: batchOutcomes)
        }
        return .init(
            claimedCount: claimedCount,
            completedCount: outcomes.count(where: { $0 == .completed }),
            releasedCount: outcomes.count(where: { $0 == .released }),
            pausedCount: outcomes.count(where: { $0 == .paused })
        )
    }
}

/// 媒体扫描工作器错误。
public enum MediaScanWorkerError: Error, Equatable, Sendable {
    /// The claim expired or was replaced; no scan result was committed.
    case leaseLost
    /// 租约时长非正。
    case invalidLeaseDuration
    /// 单轮上限非正。
    case invalidLimit
    /// 并发上限非正。
    case invalidMaximumConcurrency
}

/// 批量扫描过程中的单个结果分类。
private enum MediaWorkOutcome: Equatable, Sendable { case completed, released, paused }

private extension DurableRetryDisposition {
    /// 该处置是否为暂停。
    var isPause: Bool {
        if case .pause = self { return true }
        return false
    }
}
