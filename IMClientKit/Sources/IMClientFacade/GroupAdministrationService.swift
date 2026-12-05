import Foundation
import IMCore
import IMClientRuntime

/// Typed business operations participating in their owning directory's account lifetime.
public struct GroupAdministrationService: Sendable {
    private let service: MemberAdministrationOperationService
    private let lifetime: DirectoryLifetime
    public init(service: MemberAdministrationOperationService) { self.init(service: service, lifetime: DirectoryLifetime()) }
    init(service: MemberAdministrationOperationService, lifetime: DirectoryLifetime) { self.service = service; self.lifetime = lifetime }
    @discardableResult public func enqueue(roomID:RoomID,targetUserID:UserID,action:MemberAdministrationAction,reasonCode:ModerationReasonCode,expectedMembershipRevision:UInt64) async throws -> UUID {
        try await lifetime.run { [service] in try await service.enqueue(roomID: roomID, targetUserID: targetUserID, action: action, reasonCode: reasonCode, expectedMembershipRevision: expectedMembershipRevision) }
    }
    public func updates(roomID:RoomID) async -> AsyncThrowingStream<[MemberAdministrationPending],any Error> {
        await lifetime.observe { [service] in await service.updates(roomID: roomID) }
    }
    public func discardDraft(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.discardDraft(id: id) }
    }
    public func resumeConfirmation(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.resumeConfirmation(id: id) }
    }
    public func reconfirmDraft(id:UUID,expectedMembershipRevision:UInt64) async throws -> UUID {
        try await lifetime.run { [service] in try await service.reconfirmDraft(id: id, expectedMembershipRevision: expectedMembershipRevision) }
    }
    public func runPreparation() async throws {
        try await lifetime.run { [service] in try await service.runPreparation() }
    }
    func execute(_ claim:OperationWorkClaim) async throws {
        try await lifetime.run { [service] in try await service.execute(claim) }
    }
}
