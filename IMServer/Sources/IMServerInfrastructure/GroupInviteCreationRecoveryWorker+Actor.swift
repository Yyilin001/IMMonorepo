import IMServerApplication
import Foundation

public extension GroupInviteCreationRecoveryWorker {
    init(jobs: any GroupInviteCreationRecoveryStoring,
                coordinator: ActorInvitationCoordinator,
                deadline: @escaping @Sendable () -> ContinuousClock.Instant,
                policy: GroupInvitationPolicy = .standard,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.init(jobs: jobs,
                  invitations: ActorInvitationCreationResumer(coordinator: coordinator, deadline: deadline),
                  policy: policy, now: now)
    }
}
