import IMV2ServerApplication
import Foundation
import Logging
import IMV2Server
import IMV2ServerInfrastructure

extension GatewayBackgroundWorkers {
    func startDeliveryWorkers(_ delivery: Delivery, on workers: GatewayWorkerSupervisor) {
        let configuration = self.configuration
        let logger = self.logger
        let contentReviewWorker = delivery.contentReviewWorker
        let pushWakeWorker = delivery.pushWakeWorker
        let roomCDC = delivery.roomCDC
        _ = workers.start {
            while !Task.isCancelled {
                do { try await roomCDC.runStream() }
                catch is CancellationError { break }
                catch { V2ServiceLogging.logWorkerFailure(logger, worker: "room_cdc_stream", error: error) }
                do { try await Task.sleep(for: .milliseconds(500)) }
                catch { break }
            }
        }
        _ = workers.start {
            var after: UUID?
            var cadence = V2AdaptiveWorkerCadence(minimumIntervalMilliseconds: configuration.workerPollIntervalMilliseconds)
            while !Task.isCancelled {
                var didWork = false
                var completedPage = false
                do {
                    let page = try await roomCDC.drainPendingPages(after: after)
                    completedPage = page.completed > 0
                    didWork = page.completed > 0 || (after != nil && page.lastRoom == nil)
                    after = page.lastRoom
                    if page.failed > 0 {
                        logger.warning("room_cdc_group_page_retry", metadata: ["count": .stringConvertible(page.failed)])
                    }
                } catch is CancellationError { break }
                catch { V2ServiceLogging.logWorkerFailure(logger, worker: "room_cdc_group_pages", error: error) }
                let delay = cadence.delayAfterPass(didWork: didWork)
                if completedPage {
                    await Task.yield()
                    continue
                }
                do { try await v2Sleep(for: delay) }
                catch { break }
            }
        }
        _ = workers.start {
            var after: UUID?
            var cadence = V2AdaptiveWorkerCadence(minimumIntervalMilliseconds: configuration.workerPollIntervalMilliseconds)
            while !Task.isCancelled {
                var didWork = false
                do {
                    let discovered = try await roomCDC.discoverLargeRooms(after: after)
                    after = discovered.lastRoom
                    didWork = discovered.scheduled > 0 || after != nil
                } catch is CancellationError { break }
                catch { V2ServiceLogging.logWorkerFailure(logger, worker: "room_cdc_group_discovery", error: error) }
                do { try await v2Sleep(for: cadence.delayAfterPass(didWork: didWork)) }
                catch { break }
            }
        }
        _ = workers.start {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                    try await roomCDC.emitHeartbeat()
                } catch is CancellationError { break }
                catch { V2ServiceLogging.logWorkerFailure(logger, worker: "room_cdc_heartbeat", error: error) }
            }
        }
        workers.startPolling("user_sync_wake_relay", interval: configuration.groupEventWakePollIntervalMilliseconds, logger: logger) { cadence in
            try await delivery.userSyncWakeRelay.runOnce(limit: cadence.claimLimit(configuredLimit: configuration.workerBatchSize)).claimed > 0
        }

        if let contentReviewWorker {
            workers.startPolling("content_review_worker", interval: configuration.workerPollIntervalMilliseconds, logger: logger) { _ in
                let report = try await contentReviewWorker.runOnce(limit: configuration.workerBatchSize)
                return report.claimedCount > 0 || report.resolvedCount > 0 || report.redactedCount > 0 || report.releasedCount > 0
            }
        }
        // Unconfigured alerts retain responsibility for a bounded lifetime.
        _ = workers.start {
            while !Task.isCancelled {
                var expired = 0
                do {
                    expired = try await delivery.accountNotificationWorker.runOnce(limit: 128).expired
                    if expired > 0 { logger.info("account_notification_expired", metadata: ["count": .stringConvertible(expired)]) }
                } catch is CancellationError { break }
                catch { V2ServiceLogging.logWorkerFailure(logger, worker: "account_notification_retention", error: error) }
                do { try await v2Sleep(for: .milliseconds(expired == 128 ? 10 : 30_000)) }
                catch { break }
            }
        }
        if let pushWakeWorker {
            workers.startPolling("push_wake_worker", interval: configuration.workerPollIntervalMilliseconds, logger: logger) { _ in
                let report = try await pushWakeWorker.runOnce(limit: configuration.workerBatchSize)
                return report.admittedCount > 0 || report.sentCount > 0 || report.releasedCount > 0
            }
        }
    }
}
