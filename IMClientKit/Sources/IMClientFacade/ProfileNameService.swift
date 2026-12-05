import Foundation
import IMCore
import IMClientRuntime

public struct ProfileNameService: Sendable {
    private let service: NameOperationService
    private let lifetime: DirectoryLifetime
    public init(service: NameOperationService) { self.init(service: service, lifetime: DirectoryLifetime()) }
    init(service: NameOperationService, lifetime: DirectoryLifetime) { self.service = service; self.lifetime = lifetime }
    public func cached(_ target: NameTarget) async throws -> NameSnapshot? {
        try await lifetime.run { [service] in try await service.cached(target) }
    }
    public func refresh(_ target: NameTarget) async throws -> NameSnapshot {
        try await lifetime.run { [service] in try await service.refresh(target) }
    }
    @discardableResult public func save(_ target: NameTarget, name: String?, expectedRevision: ProfileRevision?) async throws -> UUID {
        try await lifetime.run { [service] in try await service.save(target, name: name, expectedRevision: expectedRevision) }
    }
    public func updates(_ target: NameTarget) async -> AsyncThrowingStream<NameIntentSnapshot?, any Error> {
        await lifetime.observe { [service] in await service.updates(target) }
    }
    public func baselineUpdates(_ target: NameTarget) async -> AsyncThrowingStream<NameSnapshot?, any Error> {
        await lifetime.observe { [service] in await service.baselineUpdates(target) }
    }
    public func continueConfirmation(id: UUID) async throws {
        try await lifetime.run { [service] in try await service.continueConfirmation(id: id) }
    }
    public func discard(id: UUID) async throws {
        try await lifetime.run { [service] in try await service.discard(id: id) }
    }
    func execute(_ claim: OperationWorkClaim) async throws {
        try await lifetime.run { [service] in try await service.execute(claim) }
    }
    public func handlers() -> [OperationWorkDispatcher.Handler] {
        [.init(kind: .contactAlias) { try await execute($0) }, .init(kind: .groupNickname) { try await execute($0) }]
    }
}
