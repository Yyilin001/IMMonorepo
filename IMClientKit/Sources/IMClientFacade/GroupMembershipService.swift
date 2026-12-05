import Foundation
import IMCore
import IMClientRuntime

/// Typed business operations participating in their owning directory's account lifetime.
public struct GroupMembershipService: Sendable {
    private let service: MembershipOperationService
    private let lifetime: DirectoryLifetime
    public init(service: MembershipOperationService) { self.init(service: service, lifetime: DirectoryLifetime()) }
    init(service: MembershipOperationService, lifetime: DirectoryLifetime) { self.service = service; self.lifetime = lifetime }
    public func confirmationWindow(roomID:RoomID,action:RoomMembershipAction,expectedMembershipRevision:UInt64) throws -> MembershipConfirmationWindow {
        try service.confirmationWindow(roomID: roomID, action: action, expectedMembershipRevision: expectedMembershipRevision)
    }
    @discardableResult public func enqueue(targetUserID:UserID,confirmation:MembershipConfirmationWindow) async throws -> UUID {
        try await lifetime.run { [service] in try await service.enqueue(targetUserID: targetUserID, confirmation: confirmation) }
    }
    public func updates(roomID:RoomID) async -> AsyncThrowingStream<[MembershipPending],any Error> {
        await lifetime.observe { [service] in await service.updates(roomID: roomID) }
    }
    public func discardDraft(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.discardDraft(id: id) }
    }
    public func resumeConfirmation(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.resumeConfirmation(id: id) }
    }
    public func reconfirmDraft(id:UUID,confirmation:MembershipConfirmationWindow) async throws -> UUID {
        try await lifetime.run { [service] in try await service.reconfirmDraft(id: id, confirmation: confirmation) }
    }
    public func runPreparation() async throws {
        try await lifetime.run { [service] in try await service.runPreparation() }
    }
    func execute(_ claim:OperationWorkClaim) async throws {
        try await lifetime.run { [service] in try await service.execute(claim) }
    }
}
