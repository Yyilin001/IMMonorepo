import Foundation
import IMCore

public protocol ResourcePreviewReserving: Sendable {
    func publishImportedPreviews(_ copies: [Int: StoredObjectFacts], for row: ResourceUploadSnapshot,
                                 actor: UUID, device: UUID) async throws
    func reservePreviews(for row: ResourceUploadSnapshot, actor: UUID, device: UUID,
        allocate: @escaping @Sendable (StorageBinding) throws -> StoredObjectReference) async throws -> [Int: StoredObjectReference]
}

public protocol DirectPreviewUploading: Sendable {
    func previewPlan(_ reference: StoredObjectReference, part: ResourcePreviewManifest.Part,
                     expiresAt: Date) async throws -> ResourceTransferPlan
}
