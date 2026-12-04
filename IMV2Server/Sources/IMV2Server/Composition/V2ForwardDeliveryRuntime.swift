import IMV2ServerInfrastructure
import IMV2ServerApplication
import IMV2ServerContracts
import Foundation

/// 轮询固定房间库的待投递转发，直到任务被取消。
public struct V2ForwardDeliveryRuntime: Sendable {
    private let worker: V2ForwardDeliveryWorker
    private let shardID: String
    private let minimumPollMilliseconds: Int
    private let onFailure: @Sendable () -> Void

    public init(worker: V2ForwardDeliveryWorker, shardID: String, minimumPollMilliseconds: Int = 100,
                onFailure: @escaping @Sendable () -> Void = {}) throws {
        guard minimumPollMilliseconds > 0, !shardID.isEmpty else { throw V2ForwardDeliveryError.invalidConfiguration }
        self.worker = worker
        self.shardID = shardID
        self.minimumPollMilliseconds = minimumPollMilliseconds
        self.onFailure = onFailure
    }

    public func run() async {
        let cadence = V2BoundedBusyDrainCadence(minimumIdleIntervalMilliseconds: minimumPollMilliseconds,
            maximumConsecutiveBusyPasses: 8, maximumConsecutiveBusyDurationMilliseconds: 100)
        await cadence.run {
            try await worker.runOnce(sourceShardID: shardID, limit: 4).claimed > 0
        } onFailure: { _ in onFailure() }
    }
}
