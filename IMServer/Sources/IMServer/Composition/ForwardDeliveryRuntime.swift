import IMServerInfrastructure
import IMServerApplication
import IMServerContracts
import Foundation

/// 轮询固定房间库的待投递转发，直到任务被取消。
public struct ForwardDeliveryRuntime: Sendable {
    private let worker: ForwardDeliveryWorker
    private let shardID: String
    private let minimumPollMilliseconds: Int
    private let onFailure: @Sendable () -> Void

    public init(worker: ForwardDeliveryWorker, shardID: String, minimumPollMilliseconds: Int = 100,
                onFailure: @escaping @Sendable () -> Void = {}) throws {
        guard minimumPollMilliseconds > 0, !shardID.isEmpty else { throw ForwardDeliveryError.invalidConfiguration }
        self.worker = worker
        self.shardID = shardID
        self.minimumPollMilliseconds = minimumPollMilliseconds
        self.onFailure = onFailure
    }

    public func run() async {
        let cadence = BoundedBusyDrainCadence(
            minimumIdleIntervalMilliseconds: minimumPollMilliseconds,
            maximumIdleIntervalMilliseconds: max(minimumPollMilliseconds, 5_000),
            maximumConsecutiveBusyPasses: 8,
            maximumConsecutiveBusyDurationMilliseconds: 100
        )
        await cadence.run {
            try await worker.runOnce(sourceShardID: shardID, limit: 4).claimed > 0
        } onFailure: { _ in onFailure() }
    }
}
