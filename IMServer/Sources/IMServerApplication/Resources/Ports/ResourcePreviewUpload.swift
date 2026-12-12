import Foundation
import IMCore

extension ResourcePreviewSlot {
    package func size(avatar: Bool) -> Int {
        switch self {
        case .thumbnail: avatar ? 128 : 320
        case .poster: avatar ? 256 : 1280
        }
    }
}

/// All changes run under the owner and session lock. A damaged destination stays
/// recorded until storage has fenced the key against delayed PUTs.
public enum ResourcePreviewReservationAction: Sendable {
    case acquire
    case invalidate(StoredObjectReference)
    case replaceFenced(StoredObjectReference)
}

public enum ResourcePreviewReservation: Sendable {
    case vacant(StoredObjectReference)
    case pending(StoredObjectReference)
    case replacing(StoredObjectReference)
    case stored
}

public protocol ResourcePreviewReserving: Sendable {
    func reservePreview(_ slot: ResourcePreviewSlot, action: ResourcePreviewReservationAction,
        for row: ResourceUploadSnapshot, actor: UUID, device: UUID,
        allocate: @escaping @Sendable (StorageBinding) throws -> StoredObjectReference) async throws -> ResourcePreviewReservation
    func publishImportedPreviews(_ copies: [Int: StoredObjectFacts], for row: ResourceUploadSnapshot,
                                 actor: UUID, device: UUID) async throws
    func reservePreviews(for row: ResourceUploadSnapshot, actor: UUID, device: UUID,
        allocate: @escaping @Sendable (StorageBinding) throws -> StoredObjectReference) async throws -> [Int: StoredObjectReference]
}

public protocol DirectPreviewUploading: Sendable {
    func previewPlan(_ reference: StoredObjectReference, part: ResourcePreviewManifest.Part,
                     expiresAt: Date) async throws -> ResourceTransferPlan
}
