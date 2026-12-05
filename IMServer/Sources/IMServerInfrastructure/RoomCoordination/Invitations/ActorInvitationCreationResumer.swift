import Foundation
import IMServerApplication

struct ActorInvitationCreationResumer: GroupInviteCreationResuming {
    let coordinator: ActorInvitationCoordinator
    let deadline: @Sendable () -> ContinuousClock.Instant

    func resumeCreation(_ intent: GroupInviteCreationIntent, now: Date) async throws {
        try await coordinator.resumeCreation(intent, evaluatedAt: now, deadline: deadline())
    }
}
