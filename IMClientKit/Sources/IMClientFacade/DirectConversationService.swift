import Foundation
import IMCore
import IMClientRuntime

/// Typed business operations participating in their owning directory's account lifetime.
public struct DirectConversationService: Sendable {
    private let service: DirectRoomOperationService
    private let lifetime: DirectoryLifetime
    public init(service: DirectRoomOperationService) { self.init(service: service, lifetime: DirectoryLifetime()) }
    init(service: DirectRoomOperationService, lifetime: DirectoryLifetime) { self.service = service; self.lifetime = lifetime }
    public func enqueue(publicIdentity:PublicIdentity) async throws -> UUID {
        try await lifetime.run { [service] in try await service.enqueue(publicIdentity: publicIdentity) }
    }
    public func updates() async -> AsyncThrowingStream<[DirectRoomPending],any Error> {
        await lifetime.observe { [service] in await service.updates() }
    }
    public func resume(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.resume(id: id) }
    }
    public func resumeIfNeeded(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.resumeIfNeeded(id: id) }
    }
    public func receipt(id:UUID) async throws -> DirectRoomOperationReceipt? {
        try await lifetime.run { [service] in try await service.receipt(id: id) }
    }
    public func existingLocalRoom(with userID: UserID) async throws -> RoomID? {
        try await lifetime.run { [service] in try await service.existingLocalRoom(with: userID) }
    }
    public func enqueueLocalMessage(text: String, workID: UUID) async throws {
        try await lifetime.runDurableWrite { [service] in try await service.enqueueLocalMessage(text: text, workID: workID) }
    }
    public func localMessages(workID: UUID) async throws -> [LocalDirectMessage] {
        try await lifetime.run { [service] in try await service.localMessages(workID: workID) }
    }
    public func messageUpdates() async -> AsyncThrowingStream<[LocalDirectMessage], any Error> {
        await lifetime.observe { [service] in await service.messageUpdates() }
    }
    public func prepareLocalMessages() async throws {
        try await lifetime.run { [service] in try await service.prepareLocalMessages() }
    }
    public func runLocalMessagePreparation() async throws {
        try await lifetime.run { [service] in try await service.runLocalMessagePreparation() }
    }
    func execute(_ claim:OperationWorkClaim) async throws {
        try await lifetime.run { [service] in try await service.execute(claim) }
    }
}
