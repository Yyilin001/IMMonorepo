import IMV2ServerApplication
import IMV2ServerContracts
import Foundation
import IMV2Server
import IMV2ServerInfrastructure

extension GatewayBackgroundWorkers {
    func startProjectionWorkers(_ projection: Projection, on workers: GatewayWorkerSupervisor) {
        let configuration = self.configuration
        let logger = self.logger
        // 多个投影任务通过 SKIP LOCKED 领取检查点，保留每个用户的提交顺序。
        let databaseWorkAdmission = projection.databaseWorkAdmission
        let messageWritesAreBusy = projection.messageWritesAreBusy
        let worker = projection.userProjectionWorker
        for workerIndex in 0..<configuration.userProjectionConcurrency {
            workers.start {
                var cadence = V2BoundedBusyDrainCadence(
                    minimumIdleIntervalMilliseconds:
                        configuration.workerPollIntervalMilliseconds,
                    maximumConsecutiveBusyPasses: configuration
                        .userProjectionMaximumConsecutiveBusyPasses,
                    maximumConsecutiveBusyDurationMilliseconds: configuration
                        .userProjectionBusyDrainBudgetMilliseconds
                )
                while !Task.isCancelled {
                    // 消息发送使用独立物理调度器，旧准入队列不能反映其压力。
                    // 繁忙时额外 worker 让出容量，保底 worker 仍限速推进持久投影。
                    let messagePressure = await messageWritesAreBusy()
                    let sharedPressure = configuration.databaseWorkAdmissionEnabled
                        ? await databaseWorkAdmission.snapshot().queued > 0 : false
                    if messagePressure || sharedPressure {
                        do {
                            try await v2Sleep(for: .milliseconds(max(25,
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
                        V2ServiceLogging.logWorkerFailure(logger, worker: "user_snapshot_projection", error: error)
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
                            try await v2Sleep(for: duration)
                        } catch {
                            break
                        }
                    }
                }
            }
        }
        let interval = configuration.workerPollIntervalMilliseconds
        workers.startPolling("snapshot_artifact_build", interval: interval, logger: logger) { _ in
            try await projection.snapshotArtifactBuilder.runOnce().claimed
        }
        workers.startPolling("message_state_body_compaction", interval: interval, logger: logger) { cadence in
            try await projection.messageProjectionStateBodyCompactionWorker.runOnce(
                limit: cadence.claimLimit(configuredLimit: configuration.workerBatchSize)).didWork
        }
        workers.startPolling("personal_state_delivery", interval: interval, logger: logger) { cadence in
            try await projection.userStateWorker.runOnce(
                limit: min(1024, cadence.claimLimit(configuredLimit: configuration.workerBatchSize))) > 0
        }
    }
}
