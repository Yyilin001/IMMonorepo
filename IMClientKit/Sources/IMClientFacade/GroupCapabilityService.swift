import Foundation
import IMCore
import IMClientRuntime

/// Typed business operations participating in their owning directory's account lifetime.
public struct GroupCapabilityService: Sendable {
    private let service: GroupCapabilityOperationService
    private let lifetime: DirectoryLifetime
    public init(service: GroupCapabilityOperationService) { self.init(service: service, lifetime: DirectoryLifetime()) }
    init(service: GroupCapabilityOperationService, lifetime: DirectoryLifetime) { self.service = service; self.lifetime = lifetime }
    public func confirmationWindow(roomID:RoomID,action:GroupCapabilityAction) throws -> GroupCapabilityConfirmationWindow {
        try service.confirmationWindow(roomID: roomID, action: action)
    }
    public func pinBaseline(roomID:RoomID,messageID:MessageID) async throws -> PinnedMessageBaseline {
        try await lifetime.run { [service] in try await service.pinBaseline(roomID: roomID, messageID: messageID) }
    }
    @discardableResult public func enqueue(confirmation:GroupCapabilityConfirmationWindow) async throws -> UUID {
        try await lifetime.run { [service] in try await service.enqueue(confirmation: confirmation) }
    }
    public func updates(roomID:RoomID) async -> AsyncThrowingStream<[GroupCapabilityPending],any Error> {
        await lifetime.observe { [service] in await service.updates(roomID: roomID) }
    }
    public func discardDraft(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.discardDraft(id: id) }
    }
    public func resumeConfirmation(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.resumeConfirmation(id: id) }
    }
    public func reconfirmDraft(id:UUID,confirmation:GroupCapabilityConfirmationWindow) async throws -> UUID {
        try await lifetime.run { [service] in try await service.reconfirmDraft(id: id, confirmation: confirmation) }
    }
    public func runPreparation() async throws {
        try await lifetime.run { [service] in try await service.runPreparation() }
    }
    func execute(_ claim:OperationWorkClaim) async throws {
        try await lifetime.run { [service] in try await service.execute(claim) }
    }
}
