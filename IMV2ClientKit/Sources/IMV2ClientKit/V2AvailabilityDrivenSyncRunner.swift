import Foundation

/// 运行时驱动可靠同步所需的最小接口。
///
/// 具体引擎拥有跨拉取、应用和确认的串行控制，测试可注入替身而无需建立数据库或帧连接。
public protocol V2SyncDriving: Sendable {
    /// 追赶增量直至没有更多页面或遇到快照恢复需求；接口不规定固定页数预算，错误通过抛出报告。
    func synchronizeUntilCaughtUp() async throws -> V2SyncCycleResult
    /// 完成当前持久化的快照恢复流程；成功后才允许基于新投影执行后续工作，失败通过抛出报告。
    func completePendingReset() async throws
}

extension V2SyncDriving {
    /// Snapshot activation proves only its base sequence. Pull again to cover
    /// personal events committed while that artifact was built or downloaded.
    public func synchronizeIncludingResets() async throws -> UInt64 {
        while true {
            try Task.checkCancellation()
            let result = try await synchronizeUntilCaughtUp()
            try Task.checkCancellation()
            switch result {
            case .resetPending:
                try await completePendingReset()
            case .synchronized(let applied, let hasMore):
                if !hasMore { return applied }
            }
        }
    }
}

/// Initial catch-up and availability hints share one foreground account sync.
public struct V2AvailabilityDrivenSyncRunner: Sendable {
    private let source: any V2SyncAvailabilityHintSource
    private let synchronization: V2ForegroundSyncRequests

    public init(source: any V2SyncAvailabilityHintSource, syncEngine: any V2SyncDriving,
                afterSynchronization: @escaping @Sendable () async throws -> Void = {}) {
        self.source = source
        self.synchronization = V2ForegroundSyncRequests {
            _ = try await syncEngine.synchronizeIncludingResets()
            try Task.checkCancellation()
            try await afterSynchronization()
        }
    }

    func synchronize() async throws { try await synchronization.run() }

    public func run() async throws {
        while !Task.isCancelled {
            _ = try await source.nextAvailabilityHint()
            try await synchronize()
        }
    }
}

/// Only a successful pull that *started after* a waiting hint can cover it.
/// The transport independently merges hints received while this consumer sleeps.
actor V2ForegroundSyncRequests {
    private let gate: V2SyncOperationGate
    private let operation: @Sendable () async throws -> Void
    private let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void
    private var started: UInt64 = 0
    private var completed: UInt64 = 0
    private var retryAt: ContinuousClock.Instant?

    init(gate: V2SyncOperationGate = .init(), sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
        try await ContinuousClock().sleep(until: $0)
    }, operation: @escaping @Sendable () async throws -> Void) {
        self.gate = gate
        self.sleepUntil = sleepUntil
        self.operation = operation
    }

    func run() async throws {
        let observed = started
        try await gate.run { try await self.perform(after: observed) }
    }

    private func perform(after observed: UInt64) async throws {
        guard completed <= observed else { return }
        while true {
            try Task.checkCancellation()
            if let retryAt {
                try await sleepUntil(retryAt)
                try Task.checkCancellation()
                self.retryAt = nil
            }
            started += 1
            do {
                try await operation()
                completed = started
                return
            } catch V2RealtimeTransportError.server(code: "RATE_LIMITED", retryable: true,
                                                    retryAfterSeconds: let seconds, currentRevision: _) {
                retryAt = .now.advanced(by: .seconds(max(1, Int64(seconds))))
            }
        }
    }
}
