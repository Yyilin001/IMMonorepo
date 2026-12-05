import Foundation
import IMCore

/// These identities refer to existing execution journals. There is no second
/// writable task table or UI-owned recovery state.
public enum ManagedResourceTransferID: Hashable, Sendable {
    case upload(UUID), download(UUID), serverImport(UUID)
    var kind: String { switch self { case .upload: "upload"; case .download: "download"; case .serverImport: "import" } }
    var value: UUID { switch self { case .upload(let id), .download(let id), .serverImport(let id): id } }
}

public enum ResourceTransferGroup: String, CaseIterable, Sendable { case active, attention, finished }
/// Local scheduling intent, independent of a provider's authoritative state.
public enum ResourceTransferControl: String, Sendable { case run, pause }
public enum ManagedResourceTransferAction: String, Sendable { case retry, retryCancellation, pause, resume, cancel, cancelUnbound }
public enum ResourceTransferFailure: Equatable, Sendable { case automaticDownloadRestricted, network, integrity, space, sourceUnavailable, rejected, expired, needsAttention, cancellationUnconfirmed }
public enum ManagedResourceTransferPhase: Equatable, Sendable {
    case queued, resolvingMetadata, preparing, transferring, confirming, verifying, processing, pausing, paused, cancelling
    case waitingRetry(Date), requiresAttention(ResourceTransferFailure)
    case completed, cancelled, failed(ResourceTransferFailure)
}
public enum ResourceTransferPurpose: Equatable, Sendable { case attachment, personalAvatar, groupAvatar, download, serverImport }

public struct ManagedResourceTransfer: Equatable, Identifiable, Sendable {
    public let id: ManagedResourceTransferID
    public let displayName: ResourceDisplayName?
    public let purpose: ResourceTransferPurpose
    public let mediaID: MediaID
    public let resource: ResourceKey?
    public let createdAt: Date
    public let group: ResourceTransferGroup
    public internal(set) var phase: ManagedResourceTransferPhase
    /// Nil means no authoritative byte count is available. Confirmed bytes
    /// are provider receipts, never a fabricated timer-based percentage.
    public let totalBytes: Int64?
    public let confirmedBytes: Int64?
    public internal(set) var attemptProgress: ResourceTransferAttemptProgress? = nil
    public internal(set) var waitingReason: ResourceTransferWaitingReason? = nil
    public let actions: [ManagedResourceTransferAction]
    public let cancellableMessageCount: Int?
    public let hasBusinessOwners: Bool
}

public struct ResourceTransferCursor: Equatable, Sendable {
    public let createdAt: Date
    public let id: ManagedResourceTransferID
}
public struct ResourceTransferQuery: Equatable, Sendable {
    public let group: ResourceTransferGroup?
    public let before: ResourceTransferCursor?
    public let limit: Int
    public init(group: ResourceTransferGroup? = nil, before: ResourceTransferCursor? = nil, limit: Int = 50) throws {
        guard (1...100).contains(limit) else { throw ResourceStorageError.invalidRecord }
        self.group = group; self.before = before; self.limit = limit
    }
}
public struct ResourceTransferPage: Equatable, Sendable {
    public let entries: [ManagedResourceTransfer]
    public let nextCursor: ResourceTransferCursor?
}
public enum ResourceTransferSnapshot: Equatable, Sendable {
    case available(ResourceTransferPage), unavailable
}
public enum ResourceTransferManagementError: Error, Equatable, Sendable { case actionUnavailable }
