import IMServerApplication
import Foundation
import Logging
import IMServer
import IMServerInfrastructure

extension GatewayBackgroundWorkers {
    func startDeliveryWorkers(_ delivery: Delivery, on workers: GatewayWorkerSupervisor) {
        let configuration = self.configuration
        let logger = self.logger
        let contentReviewWorker = delivery.contentReviewWorker
        let leaderGate = delivery.workerLeaderGate
        for (cdcIndex, roomCDC) in delivery.roomCDCWorkers.enumerated() {
            let cdcWorkKey = cdcIndex < delivery.roomCDCWorkKeys.count
                ? delivery.roomCDCWorkKeys[cdcIndex]
                : GatewayOwnerMaintenanceAssembly.roomCDCWorkKey(databaseURL: "\(cdcIndex)")
            _ = workers.start {
                while !Task.isCancelled {
                    guard leaderGate.isLeader(workKey: cdcWorkKey) else {
                        do { try await Task.sleep(for: .milliseconds(500)) } catch { break }
                        continue
                    }
                    do { try await roomCDC.runStream() }
                    catch is CancellationError { break }
                    catch { ServiceLogging.logWorkerFailure(logger, worker: "room_cdc_stream", error: error) }
                    do { try await Task.sleep(for: .milliseconds(500)) }
                    catch { break }
                }
            }
            _ = workers.start {
                var after: UUID?
                var cadence = AdaptiveWorkerCadence(minimumIntervalMilliseconds: configuration.workerPollIntervalMilliseconds)
                while !Task.isCancelled {
                    guard leaderGate.isLeader(workKey: cdcWorkKey) else {
                        after = nil
                        do { try await sleep(for: .milliseconds(500)) } catch { break }
                        continue
                    }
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
                    catch { ServiceLogging.logWorkerFailure(logger, worker: "room_cdc_group_pages", error: error) }
                    let delay = cadence.delayAfterPass(didWork: didWork)
                    if completedPage {
                        await Task.yield()
                        continue
                    }
                    do { try await sleep(for: delay) }
                    catch { break }
                }
            }
            _ = workers.start {
                var after: UUID?
                var cadence = AdaptiveWorkerCadence(minimumIntervalMilliseconds: configuration.workerPollIntervalMilliseconds)
                while !Task.isCancelled {
                    guard leaderGate.isLeader(workKey: cdcWorkKey) else {
                        after = nil
                        do { try await sleep(for: .milliseconds(500)) } catch { break }
                        continue
                    }
                    var didWork = false
                    do {
                        let discovered = try await roomCDC.discoverLargeRooms(after: after)
                        after = discovered.lastRoom
                        didWork = discovered.scheduled > 0 || after != nil
                    } catch is CancellationError { break }
                    catch { ServiceLogging.logWorkerFailure(logger, worker: "room_cdc_group_discovery", error: error) }
                    do { try await sleep(for: cadence.delayAfterPass(didWork: didWork)) }
                    catch { break }
                }
            }
            _ = workers.start {
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(2))
                        guard leaderGate.isLeader(workKey: cdcWorkKey) else { continue }
                        try await roomCDC.emitHeartbeat()
                    } catch is CancellationError { break }
                    catch { ServiceLogging.logWorkerFailure(logger, worker: "room_cdc_heartbeat", error: error) }
                }
            }
        }
        if let contentReviewWorker {
            workers.startPolling("content_review_worker", interval: configuration.workerPollIntervalMilliseconds, logger: logger) { _ in
                let report = try await contentReviewWorker.runOnce(limit: configuration.workerBatchSize)
                return report.claimedCount > 0 || report.resolvedCount > 0 || report.redactedCount > 0 || report.releasedCount > 0
            }
        }
        if case .apns = configuration.push {
            workers.startPolling("account_notification_worker", interval: configuration.workerPollIntervalMilliseconds, logger: logger) { _ in
                let report = try await delivery.accountNotificationWorker.runOnce(
                    limit: min(128, max(1, configuration.workerBatchSize))
                )
                if report.expired > 0 {
                    logger.info("account_notification_expired", metadata: ["count": .stringConvertible(report.expired)])
                }
                return report.claimed > 0 || report.expired == 128
            }
        } else {
            // Unconfigured alerts retain responsibility for a bounded lifetime.
            _ = workers.start {
                while !Task.isCancelled {
                    var expired = 0
                    do {
                        expired = try await delivery.accountNotificationWorker.runOnce(limit: 128).expired
                        if expired > 0 { logger.info("account_notification_expired", metadata: ["count": .stringConvertible(expired)]) }
                    } catch is CancellationError { break }
                    catch { ServiceLogging.logWorkerFailure(logger, worker: "account_notification_retention", error: error) }
                    do { try await sleep(for: .milliseconds(expired == 128 ? 10 : 30_000)) }
                    catch { break }
                }
            }
        }
    }
}
