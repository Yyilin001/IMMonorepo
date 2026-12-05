import Foundation
import IMCore
import IMClientRuntime

/// Typed business operations participating in their owning directory's account lifetime.
public struct GroupInvitationService: Sendable {
    private let service: InvitationOperationService
    private let lifetime: DirectoryLifetime
    public init(service: InvitationOperationService) { self.init(service: service, lifetime: DirectoryLifetime()) }
    init(service: InvitationOperationService, lifetime: DirectoryLifetime) { self.service = service; self.lifetime = lifetime }
    public func baseline(roomID:RoomID) async throws -> GroupInvitationOperationBaseline {
        try await lifetime.run { [service] in try await service.baseline(roomID: roomID) }
    }
    public func confirmation(roomID:RoomID,action:GroupInvitationOperationAction,operationID:UUID=UUID()) async throws -> InvitationConfirmationWindow {
        try await lifetime.run { [service] in try await service.confirmation(roomID: roomID, action: action, operationID: operationID) }
    }
    @discardableResult public func enqueue(_ confirmation:InvitationConfirmationWindow,authorization:GroupInvitationSecretAuthorization?=nil) async throws -> UUID {
        try await lifetime.run { [service] in try await service.enqueue(confirmation, authorization: authorization) }
    }
    public func updates(roomID:RoomID) async -> AsyncThrowingStream<[InvitationPending],any Error> {
        await lifetime.observe { [service] in await service.updates(roomID: roomID) }
    }
    public func discard(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.discard(id: id) }
    }
    public func resume(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.resume(id: id) }
    }
    public func closeOriginal(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.closeOriginal(id: id) }
    }
    public func reconfirm(id:UUID,confirmation:InvitationConfirmationWindow) async throws -> UUID {
        try await lifetime.run { [service] in try await service.reconfirm(id: id, confirmation: confirmation) }
    }
    public func runPreparation() async throws {
        try await lifetime.run { [service] in try await service.runPreparation() }
    }
    func execute(_ claim:OperationWorkClaim) async throws {
        try await lifetime.run { [service] in try await service.execute(claim) }
    }
    public func releaseProtectedSecrets() async throws {
        try await lifetime.run { [service] in try await service.releaseProtectedSecrets() }
    }
}
