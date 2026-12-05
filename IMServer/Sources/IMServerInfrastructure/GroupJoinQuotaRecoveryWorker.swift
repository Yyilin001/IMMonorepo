import IMServerApplication
import FluentKit
import Foundation

extension PostgresGroupJoinQuotaStore: GroupJoinQuotaRecoveryStoring {}

public extension GroupJoinQuotaRecoveryWorker {
    init(controlDatabase: any Database, coordinator: ActorInvitationCoordinator,
         deadline: @escaping @Sendable () -> ContinuousClock.Instant,
         now: @escaping @Sendable () -> Date = Date.init) {
        self.init(jobs: PostgresGroupJoinQuotaStore(database: controlDatabase),
                  resume: { intent, _ in try await coordinator.resumeSubmission(intent, deadline: deadline()) },
                  now: now)
    }
}
