import Foundation
import IMCore

/// The upload facts required by orchestration. Persistence encoding stays in the adapter.
public enum ResourceUploadPhase: Equatable, Sendable {
    case created, uploading, finalizing, completed, cancelled, expired, failed
}

public enum ResourceMediaPhase: Equatable, Sendable {
    case pendingUpload, scanning, available, expired, failed
}

public struct ResourceUploadSnapshot: Sendable {
    public let sessionID: UUID
    public let mediaID: UUID
    public let generation: Int64
    public let phase: ResourceUploadPhase
    public let mediaPhase: ResourceMediaPhase
    public let request: ResourceUploadRequest
    public let placement: StoredObjectReference
    public let expiresAt: Date
    public let claimToken: UUID?
    public init(sessionID: UUID, mediaID: UUID, generation: Int64, phase: ResourceUploadPhase,
                mediaPhase: ResourceMediaPhase, request: ResourceUploadRequest,
                placement: StoredObjectReference, expiresAt: Date, claimToken: UUID?) {
        self.sessionID = sessionID; self.mediaID = mediaID; self.generation = generation
        self.phase = phase; self.mediaPhase = mediaPhase; self.request = request
        self.placement = placement; self.expiresAt = expiresAt; self.claimToken = claimToken
    }
}

public protocol ResourceLifecyclePort: Sendable {
    var authorizationExpiresAt: Date? { get }
    var backgroundDelegationExpiresAt: Date? { get }
    func create(request: ResourceUploadRequest, home: ResourceHome, actor: UserID, device: DeviceID,
                allocate: @escaping @Sendable () throws -> StoredObjectReference,
                expiresAt: Date, now: Date) async throws -> ResourceUploadSnapshot
    /// Resolve the required access check without loading the full upload declaration.
    func uploadUsage(session: UUID, actor: UUID, device: UUID) async throws -> ResourceUsage
    func upload(session: UUID, actor: UUID, device: UUID) async throws -> ResourceUploadSnapshot
    func claimUploadFinalize(session: UUID, generation: Int64, actor: UUID, device: UUID, now: Date) async throws -> ResourceUploadSnapshot
    func publishUpload(_ claim: ResourceUploadSnapshot, facts: StoredObjectFacts, actor: UUID, device: UUID, now: Date) async throws
    func cancelUpload(session: UUID, generation: Int64, actor: UUID, device: UUID, now: Date) async throws -> ResourceUploadSnapshot
}

public typealias ResourceStoreResolving = @Sendable (ResourceHome, ResourceUsage?, UserID, DeviceID) async throws -> any ResourceLifecyclePort
