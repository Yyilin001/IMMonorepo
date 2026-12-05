import Foundation
import IMCore
import IMClientRuntime

/// Typed business operations participating in their owning directory's account lifetime.
public struct RelationshipService: Sendable {
    private let service: SocialOperationService
    private let lifetime: DirectoryLifetime
    public init(service: SocialOperationService) { self.init(service: service, lifetime: DirectoryLifetime()) }
    init(service: SocialOperationService, lifetime: DirectoryLifetime) { self.service = service; self.lifetime = lifetime }
    public func updates() async -> AsyncThrowingStream<[SocialOperationPending],any Error> {
        await lifetime.observe { [service] in await service.updates() }
    }
    public func proposalUpdates() async -> AsyncThrowingStream<[SocialOperationProposal],any Error> {
        await lifetime.observe { [service] in await service.proposalUpdates() }
    }
    public func saveProposal(action:SocialOperationAction,target:UserID) async throws -> UUID {
        try await lifetime.run { [service] in try await service.saveProposal(action: action, target: target) }
    }
    public func discardProposal(id:UUID) async throws {
        try await lifetime.run { [service] in try await service.discardProposal(id: id) }
    }
    public func confirmProposal(id:UUID,snapshot:SocialOperationSnapshot) async throws {
        try await lifetime.run { [service] in try await service.confirmProposal(id: id, snapshot: snapshot) }
    }
    public func baseline(targetUserID:UserID) async throws -> SocialOperationSnapshot {
        try await lifetime.run { [service] in try await service.baseline(targetUserID: targetUserID) }
    }
    @discardableResult public func enqueue(action:SocialOperationAction,targetUserID:UserID) async throws -> UUID {
        try await lifetime.run { [service] in try await service.enqueue(action: action, targetUserID: targetUserID) }
    }
    @discardableResult public func enqueue(action:SocialOperationAction,snapshot:SocialOperationSnapshot,proposalID:UUID?=nil,confirmedAt:Date=Date(),monotonicDeadline:ContinuousClock.Instant?=nil) async throws -> UUID {
        try await lifetime.run { [service] in try await service.enqueue(action: action, snapshot: snapshot, proposalID: proposalID, confirmedAt: confirmedAt, monotonicDeadline: monotonicDeadline) }
    }
    public func resumeConfirmation(workID:UUID) async throws {
        try await lifetime.run { [service] in try await service.resumeConfirmation(workID: workID) }
    }
    func execute(_ claim:OperationWorkClaim) async throws {
        try await lifetime.run { [service] in try await service.execute(claim) }
    }
}
