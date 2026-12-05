import Foundation
import IMCore
import IMClientRuntime

/// Typed business operations participating in their owning directory's account lifetime.
public struct GroupCreationService: Sendable {
    private let service: GroupCreationOperationService
    private let lifetime: DirectoryLifetime
    public init(service: GroupCreationOperationService) { self.init(service: service, lifetime: DirectoryLifetime()) }
    init(service: GroupCreationOperationService, lifetime: DirectoryLifetime) { self.service = service; self.lifetime = lifetime }
    public func enqueue(title:String,members:[UserID]) async throws -> UUID {
        try await lifetime.run { [service] in try await service.enqueue(title: title, members: members) }
    }
    public func updates() async -> AsyncThrowingStream<Void,any Error> {
        await lifetime.observe { [service] in await service.updates() }
    }
    public func latest() async throws -> GroupCreationPending? {
        try await lifetime.run { [service] in try await service.latest() }
    }
    public func pending(id:UUID) async throws -> GroupCreationPending {
        try await lifetime.run { [service] in try await service.pending(id: id) }
    }
    public func requestCancellation(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.requestCancellation(id: id) }
    }
    public func resume(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.resume(id: id) }
    }
    func execute(_ claim:OperationWorkClaim) async throws {
        try await lifetime.run { [service] in try await service.execute(claim) }
    }
}
