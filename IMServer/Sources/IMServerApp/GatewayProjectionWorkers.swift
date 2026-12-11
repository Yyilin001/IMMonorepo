import IMServerApplication
import IMServerContracts
import Foundation
import IMServer
import IMServerInfrastructure

extension GatewayBackgroundWorkers {
    func startProjectionWorkers(_ projection: Projection, on workers: GatewayWorkerSupervisor) {
        let configuration = self.configuration
        let logger = self.logger
        // 多个投影任务通过 SKIP LOCKED 领取检查点，保留每个用户的提交顺序。
        let databaseWorkAdmission = projection.databaseWorkAdmission
        let messageWritesAreBusy = projection.messageWritesAreBusy
        let leaderGate = projection.workerLeaderGate
        for (shardIndex, worker) in projection.userProjectionWorkers.enumerated() {
            let workKey = shardIndex < projection.userShardWorkKeys.count
                ? projection.userShardWorkKeys[shardIndex]
                : GatewayOwnerMaintenanceAssembly.userShardWorkKey(index: shardIndex)
            for workerIndex in 0..<configuration.userProjectionConcurrency {
                workers.start {
                    var cadence = BoundedBusyDrainCadence(
                        minimumIdleIntervalMilliseconds:
                            configuration.workerPollIntervalMilliseconds,
                        maximumConsecutiveBusyPasses: configuration
                            .userProjectionMaximumConsecutiveBusyPasses,
                        maximumConsecutiveBusyDurationMilliseconds: configuration
                            .userProjectionBusyDrainBudgetMilliseconds
                    )
                    while !Task.isCancelled {
                        guard leaderGate.isLeader(workKey: workKey) else {
                            do { try await sleep(for: .milliseconds(500)) } catch { break }
                            continue
                        }
                        // 消息发送使用独立物理调度器，旧准入队列不能反映其压力。
                        // 繁忙时额外 worker 让出容量，保底 worker 仍限速推进持久投影。
                        let messagePressure = await messageWritesAreBusy()
                        let sharedPressure = await databaseWorkAdmission.snapshot().queued > 0
                        if messagePressure || sharedPressure {
                            do {
                                try await sleep(for: .milliseconds(max(25,
                                    configuration.workerPollIntervalMilliseconds)))
                            } catch { break }
                            if workerIndex > 0 { continue }
                        }
                        let passStartedAt = ContinuousClock.now
                        var didWork = false
                        do {
                            didWork = try await worker.runOnce().claimed
                        } catch is CancellationError {
                            break
                        } catch {
                            ServiceLogging.logWorkerFailure(logger, worker: "user_snapshot_projection", error: error)
                        }
                        let passDuration = passStartedAt.duration(to: .now)
                        switch cadence.decisionAfterPass(
                            didWork: didWork,
                            passDuration: passDuration
                        ) {
                        case .continueImmediately:
                            continue
                        case .yield:
                            await Task.yield()
                        case .sleep(let duration):
                            do {
                                try await sleep(for: duration)
                            } catch {
                                break
                            }
                        }
                    }
                }
            }
        }
        let interval = configuration.workerPollIntervalMilliseconds
        for (shardIndex, snapshotArtifactBuilder) in projection.snapshotArtifactBuilders.enumerated() {
            let workKey = shardIndex < projection.userShardWorkKeys.count
                ? projection.userShardWorkKeys[shardIndex]
                : GatewayOwnerMaintenanceAssembly.userShardWorkKey(index: shardIndex)
            workers.startPolling("snapshot_artifact_build", interval: interval, logger: logger) { _ in
                guard leaderGate.isLeader(workKey: workKey) else { return false }
                return try await snapshotArtifactBuilder.runOnce().claimed
            }
        }
        workers.startPolling("message_state_body_compaction", interval: interval, logger: logger) { cadence in
            try await projection.messageProjectionStateBodyCompactionWorker.runOnce(
                limit: cadence.claimLimit(configuredLimit: configuration.workerBatchSize)).didWork
        }
        if let userStateWorker = projection.userStateWorker {
            workers.startPolling("personal_state_delivery", interval: interval, logger: logger) { cadence in
                guard leaderGate.isLeader(workKey: GatewayOwnerMaintenanceAssembly.userStateWorkKey) else { return false }
                return try await userStateWorker.runOnce(
                    limit: min(1024, cadence.claimLimit(configuredLimit: configuration.workerBatchSize))) > 0
            }
        }
    }
}
