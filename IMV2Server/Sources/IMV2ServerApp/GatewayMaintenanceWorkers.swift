import IMV2ServerApplication
import Logging
import Foundation
import IMV2Server
import IMV2ServerInfrastructure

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

    func startMaintenanceWorkers(_ maintenance: Maintenance, on workers: GatewayWorkerSupervisor, maintenanceCadence: V2MaintenanceCadence) {
        let configuration = self.configuration
        let logger = self.logger
        let revocations = deviceRevocationWorker

        workers.startPolling("revoked_device_projection_cleanup", interval: configuration.workerPollIntervalMilliseconds, logger: logger) { _ in
            try await maintenance.revokedDeviceProjectionCleanupWorker.runOnce(limit: configuration.workerBatchSize) > 0
        }
        let backlogCadence = V2BoundedBusyDrainCadence(
            minimumIdleIntervalMilliseconds: configuration.backlogMaintenanceIdlePollIntervalMilliseconds,
            maximumConsecutiveBusyPasses: configuration.backlogMaintenanceMaximumConsecutiveBusyPasses,
            maximumConsecutiveBusyDurationMilliseconds: configuration.backlogMaintenanceBusyDrainBudgetMilliseconds)
        workers.start {
            await backlogCadence.run {
                try await maintenance.controlPlaneHousekeepingWorker.runOnce(limit: configuration.workerBatchSize).didWork
            } onFailure: { V2ServiceLogging.logWorkerFailure(logger, worker: "control_plane_housekeeping", error: $0) }
        }
        workers.start {
            await backlogCadence.run {
                try await maintenance.syncLogCompactionWorker.runOnce(userLimit: min(8, configuration.workerBatchSize), rowLimit: configuration.workerBatchSize).didWork
            } onFailure: { V2ServiceLogging.logWorkerFailure(logger, worker: "user_sync_log_compaction", error: $0) }
        }
        workers.start {
            var nextMaintenanceAt: ContinuousClock.Instant?
            var cadence = V2AdaptiveWorkerCadence(minimumIntervalMilliseconds: configuration.workerPollIntervalMilliseconds)
            while !Task.isCancelled {
                do {
                    let limit = configuration.workerBatchSize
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
                    try await v2Sleep(for: cadence.delayAfterPass(didWork: security == true || receipts == true || revoked == true))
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
        V2ServiceLogging.logWorkerFailure(logger, worker: name, error: error)
        return nil
    }
}

private extension GatewayBackgroundWorkers.Maintenance {
    func runScheduled(configuration: V2GatewayRuntimeConfiguration, logger: Logger) async throws {
        let limit = configuration.workerBatchSize
        let forwardLimit = min(1_024, max(1, limit))
        try await maintenanceStep("moderation_audit_retention_worker", logger: logger) {
            _ = try await moderationAuditRetentionWorker.runOnce(limit: limit)
        }
        try await maintenanceStep("media_retention_worker", logger: logger) {
            _ = try await mediaRetentionWorker.runOnce(limit: limit)
        }
        try await maintenanceStep("room_log_retention_worker", logger: logger) {
            _ = try await roomMaintenanceWorker.runRetention(limit: limit,
                mode: configuration.roomLogRetentionMode,
                window: configuration.roomLogRetentionWindowSeconds)
            _ = try await roomMaintenanceWorker.runBookkeeping(limit: limit,
                retention: 7 * 86_400,
                idempotencyRetention: TimeInterval(configuration.idempotencyRetentionSeconds),
                rowLimitPerRoom: limit)
        }
        try await maintenanceStep("sync_capability_housekeeping", logger: logger) {
            _ = try await syncHousekeepingWorker.runOnce(limit: limit)
        }
        try await maintenanceStep("snapshot_projection_history_cleanup", logger: logger) {
            _ = try await projectionVersionGCWorker.runOnce(limit: limit)
        }
        try await maintenanceStep("completed_personal_event_cleanup", logger: logger) {
            _ = try await personalEventGCWorker.runOnce(limit: limit)
        }
        try await maintenanceStep("shared_message_state_cleanup", logger: logger) {
            _ = try await messageProjectionStateGCWorker.runOnce(limit: limit)
        }
        try await maintenanceStep("terminal_forward_export_compaction", logger: logger) {
            _ = try await PostgresV2ForwardExportCompactor(database: forwardDatabase).runOnce(
                limit: forwardLimit)
        }
        try await maintenanceStep("terminal_forward_inbox_compaction", logger: logger) {
            _ = try await PostgresV2ForwardInboxCompactor(database: forwardDatabase).runOnce(
                limit: forwardLimit)
        }
    }
}
