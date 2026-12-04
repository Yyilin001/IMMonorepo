import Foundation

public struct V2PreparedGroupEventPageCacheSnapshot: Equatable, Sendable {
    /// 当前条目数。
    public let entries: Int
    /// 当前占用字节数。
    public let bytes: Int
    /// 命中次数。
    public let hits: UInt64
    /// 未命中次数。
    public let misses: UInt64
    /// 淘汰次数。
    public let evictions: UInt64

    package init(entries: Int, bytes: Int, hits: UInt64, misses: UInt64,
                 evictions: UInt64) {
        self.entries = entries
        self.bytes = bytes
        self.hits = hits
        self.misses = misses
        self.evictions = evictions
    }
}

public struct V2DirectSendPolicyCacheSnapshot: Equatable, Sendable {
    /// 当前条目数。
    public let entries: Int
    /// 命中次数。
    public let hits: UInt64
    /// 未命中次数。
    public let misses: UInt64
    /// 写入次数。
    public let insertions: UInt64
    /// 因容量淘汰的次数。
    public let evictions: UInt64
    /// 因过期移除的次数。
    public let expirations: UInt64

    package init(entries: Int, hits: UInt64, misses: UInt64,
                 insertions: UInt64, evictions: UInt64, expirations: UInt64) {
        self.entries = entries
        self.hits = hits
        self.misses = misses
        self.insertions = insertions
        self.evictions = evictions
        self.expirations = expirations
    }
}

public struct V2LivePresenceRenewalBatcherSnapshot: Equatable, Sendable {
    /// 当前待刷新连接数。
    public let pendingConnections: Int
    /// 累计提交的续租请求数。
    public let submittedRequests: UInt64
    /// 已执行的批次数。
    public let executedBatches: UInt64
    /// 失败的批次数。
    public let failedBatches: UInt64
    /// 历史最大批次规模。
    public let largestBatch: Int

    /// 保存快照。
    ///
    /// - Parameters:
    ///   - pendingConnections: 待刷新连接数。
    ///   - submittedRequests: 累计请求数。
    ///   - executedBatches: 已执行批次数。
    ///   - failedBatches: 失败批次数。
    ///   - largestBatch: 历史最大批次规模。
    public init(
        pendingConnections: Int,
        submittedRequests: UInt64,
        executedBatches: UInt64,
        failedBatches: UInt64,
        largestBatch: Int
    ) {
        self.pendingConnections = pendingConnections
        self.submittedRequests = submittedRequests
        self.executedBatches = executedBatches
        self.failedBatches = failedBatches
        self.largestBatch = largestBatch
    }
}
