import IMServerApplication
import Logging
import Foundation
import IMServer
import IMServerInfrastructure

extension GatewayBackgroundWorkers {
    func startLocalDeviceRevocation(on workers: GatewayWorkerSupervisor) {
        let worker = self.deviceRevocationWorker
        let interval = configuration.workerPollIntervalMilliseconds
        let limit = configuration.workerBatchSize
        let logger = logger
        workers.startPolling("device_revocation_worker", interval: interval, logger: logger) { _ in
            try await worker.runOnce(limit: limit) > 0
        }
    }

    func startMaintenanceWorkers(_ maintenance: Maintenance, on workers: GatewayWorkerSupervisor, maintenanceCadence: MaintenanceCadence) {
        let configuration = self.configuration
        let logger = self.logger
        let revocations = deviceRevocationWorker

        let backlogCadence = BoundedBusyDrainCadence(
            minimumIdleIntervalMilliseconds: configuration.backlogMaintenanceIdlePollIntervalMilliseconds,
            maximumConsecutiveBusyPasses: configuration.backlogMaintenanceMaximumConsecutiveBusyPasses,
            maximumConsecutiveBusyDurationMilliseconds: configuration.backlogMaintenanceBusyDrainBudgetMilliseconds)
        workers.start {
            await backlogCadence.run {
                try await maintenance.controlPlaneHousekeepingWorker.runOnce(limit: configuration.workerBatchSize).didWork
            } onFailure: { ServiceLogging.logWorkerFailure(logger, worker: "control_plane_housekeeping", error: $0) }
        }
        for syncLogCompactionWorker in maintenance.syncLogCompactionWorkers {
            workers.start {
                await backlogCadence.run {
                    try await syncLogCompactionWorker.runOnce(userLimit: min(8, configuration.workerBatchSize), rowLimit: configuration.workerBatchSize).didWork
                } onFailure: { ServiceLogging.logWorkerFailure(logger, worker: "user_sync_log_compaction", error: $0) }
            }
        }
        workers.start {
            var nextMaintenanceAt: ContinuousClock.Instant?
            var cadence = AdaptiveWorkerCadence(minimumIntervalMilliseconds: configuration.workerPollIntervalMilliseconds)
            while !Task.isCancelled {
                do {
                    let limit = configuration.workerBatchSize
                    let revokedProjections = try await maintenanceStep("revoked_device_projection_cleanup", logger: logger) {
                        try await maintenance.revokedDeviceProjectionCleanupWorker.runOnce(limit: limit) > 0
                    }
                    let security = try await maintenanceStep("profile_security_invalidation", logger: logger) {
                        let report = try await maintenance.profileSecurityInvalidationWorker.runOnce(limit: limit)
                        return report.claimedUpdateCount > 0 || report.projectedRecipientCount > 0 || report.completedUpdateCount > 0
                    }
                    let receipts = try await maintenanceStep("read_receipt_preference_propagation", logger: logger) {
                        let report = try await maintenance.readReceiptPreferencePropagationWorker.runOnce(limit: limit)
                        return report.claimedOperationCount > 0 || report.projectedRoomCount > 0 || report.completedOperationCount > 0 ||
                            report.releasedOperationCount > 0 || report.pausedOperationCount > 0
                    }
                    let revoked = try await maintenanceStep("device_revocation_worker", logger: logger) {
                        try await revocations.runOnce(limit: limit) > 0
                    }
                    let now = ContinuousClock.now
                    if maintenanceCadence.isDue(now: now, nextScheduledAt: nextMaintenanceAt) {
                        try await maintenance.runScheduled(configuration: configuration, logger: logger)
                        nextMaintenanceAt = maintenanceCadence.nextScheduledAt(after: now)
                    }
                    try await sleep(for: cadence.delayAfterPass(didWork: revokedProjections == true || security == true || receipts == true || revoked == true))
                } catch { return }
            }
        }
    }
}

/// Ordinary failures leave later maintenance steps eligible. Cancellation stops the entire pass.
@discardableResult
func maintenanceStep<T>(_ name: String, logger: Logger, _ operation: () async throws -> T) async throws -> T? {
    try Task.checkCancellation()
    do { return try await operation() }
    catch is CancellationError { throw CancellationError() }
    catch {
        ServiceLogging.logWorkerFailure(logger, worker: name, error: error)
        return nil
    }
}

private extension GatewayBackgroundWorkers.Maintenance {
    func runScheduled(configuration: GatewayRuntimeConfiguration, logger: Logger) async throws {
        let limit = configuration.workerBatchSize
        let forwardLimit = min(1_024, max(1, limit))
        try await maintenanceStep("moderation_audit_retention_worker", logger: logger) {
            _ = try await moderationAuditRetentionWorker.runOnce(limit: limit)
        }
        for worker in mediaRetentionWorkers {
            try await maintenanceStep("media_retention_worker", logger: logger) {
                _ = try await worker.runOnce(limit: limit)
            }
        }
        for roomMaintenanceWorker in roomMaintenanceWorkers {
            try await maintenanceStep("room_log_retention_worker", logger: logger) {
                _ = try await roomMaintenanceWorker.runRetention(limit: limit,
                    mode: configuration.roomLogRetentionMode,
                    window: configuration.roomLogRetentionWindowSeconds)
                _ = try await roomMaintenanceWorker.runBookkeeping(limit: limit,
                    retention: 7 * 86_400,
                    idempotencyRetention: TimeInterval(configuration.idempotencyRetentionSeconds),
                    rowLimitPerRoom: limit)
            }
        }
        for syncHousekeepingWorker in syncHousekeepingWorkers {
            try await maintenanceStep("sync_capability_housekeeping", logger: logger) {
                _ = try await syncHousekeepingWorker.runOnce(limit: limit)
            }
        }
        for projectionVersionGCWorker in projectionVersionGCWorkers {
            try await maintenanceStep("snapshot_projection_history_cleanup", logger: logger) {
                _ = try await projectionVersionGCWorker.runOnce(limit: limit)
            }
        }
        try await maintenanceStep("completed_personal_event_cleanup", logger: logger) {
            _ = try await personalEventGCWorker.runOnce(limit: limit)
        }
        try await maintenanceStep("shared_message_state_cleanup", logger: logger) {
            _ = try await messageProjectionStateGCWorker.runOnce(limit: limit)
        }
        for forwardDatabase in forwardDatabases {
            try await maintenanceStep("terminal_forward_export_compaction", logger: logger) {
                _ = try await PostgresForwardExportCompactor(database: forwardDatabase).runOnce(
                    limit: forwardLimit)
            }
            try await maintenanceStep("terminal_forward_inbox_compaction", logger: logger) {
                _ = try await PostgresForwardInboxCompactor(database: forwardDatabase).runOnce(
                    limit: forwardLimit)
            }
        }
    }
}
