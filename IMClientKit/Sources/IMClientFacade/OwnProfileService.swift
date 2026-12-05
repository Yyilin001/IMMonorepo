import Foundation
import IMCore
import IMClientRuntime

public struct OwnProfileService: Sendable, ProfileIntentManaging {
    private let service: ProfileIntentService
    private let lifetime: DirectoryLifetime
    public init(service: ProfileIntentService) { self.init(service: service, lifetime: DirectoryLifetime()) }
    init(service: ProfileIntentService, lifetime: DirectoryLifetime) { self.service = service; self.lifetime = lifetime }
    public func pendingIntent() async throws -> ProfileIntent? {
        try await lifetime.run { [service] in try await service.pendingIntent() }
    }
    public func localProfile() async throws -> ProfileView? {
        try await lifetime.run { [service] in try await service.localProfile() }
    }
    public func currentProfile() async throws -> ProfileView {
        try await lifetime.run { [service] in try await service.currentProfile() }
    }
    public func refreshProfile() async throws -> ProfileView {
        try await lifetime.run { [service] in try await service.refreshProfile() }
    }
    public func enqueue(expectedRevision: ProfileRevision, patch: ProfilePatch, avatarUpload: ProfileAvatarUpload? = nil) async throws -> ProfileIntent {
        try await lifetime.run { [service] in try await service.enqueue(expectedRevision: expectedRevision, patch: patch, avatarUpload: avatarUpload) }
    }
    public func enqueueImportedAvatar(expectedRevision: ProfileRevision, patch: ProfilePatch, source: ProfileAvatarImport) async throws -> ProfileIntent {
        try await lifetime.run { [service] in try await service.enqueueImportedAvatar(expectedRevision: expectedRevision, patch: patch, source: source) }
    }
    public func resumeOrReapply(intentID: UUID) async throws -> ProfileIntent {
        try await lifetime.run { [service] in try await service.resumeOrReapply(intentID: intentID) }
    }
    public func discard(intentID: UUID) async throws {
        try await lifetime.run { [service] in try await service.discard(intentID: intentID) }
    }
    public func observe(intentID: UUID) async -> AsyncThrowingStream<ProfileIntentStatus, Error> {
        await lifetime.observe { [service] in await service.observe(intentID: intentID) }
    }
    public func runPreparation() async throws {
        try await lifetime.run { [service] in try await service.runPreparation() }
    }
    func execute(_ claim: OperationWorkClaim) async throws {
        try await lifetime.run { [service] in try await service.execute(claim) }
    }
    public func handlers() -> [OperationWorkDispatcher.Handler] {
        [.init(kind: .profileUpdate) { try await execute($0) }]
    }
}
