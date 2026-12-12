import Foundation
import ImageIO
import UIKit
import IMCore
import Testing
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMApp

@MainActor
func testAvatarPNG() throws -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: 500, height: 280), format: format).pngData { drawing in
        UIColor.red.setFill()
        drawing.fill(CGRect(x: 0, y: 0, width: 500, height: 280))
        UIColor.blue.setFill()
        drawing.fill(CGRect(x: 110, y: 0, width: 280, height: 280))
    }
}

@MainActor
struct AttachmentStagingLifecycleTests {
    @Test("normalized bytes obey the same selection limits and reject cancelled or closed callers")
    func normalizedPhotoAdmissionAndClose() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "photo-original-admission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await OriginalResourceTestFixture(root: root, policy: .init(maximumFileBytes: 65536, maximumFileCount: 1))
        await #expect(throws: ConversationAttachmentStagingError.invalidByteCount) {
            try await fixture.stager.stageNormalizedPhoto(.init(data: Data(), format: .jpeg), purpose: .personalAvatar)
        }
        await #expect(throws: ConversationAttachmentStagingError.fileTooLarge) {
            try await fixture.stager.stageNormalizedPhoto(.init(data: Data(repeating: 1, count: 65537), format: .jpeg), purpose: .personalAvatar)
        }
        await #expect(throws: ConversationAttachmentStagingError.previewGenerationFailed) {
            try await fixture.stager.stageNormalizedPhoto(.init(data: Data([1,2,3]), format: .png), purpose: .personalAvatar)
        }
        let photo = NormalizedPhoto(data: try testAvatarPNG(), format: .png)
        let draft = try await fixture.stager.stageNormalizedPhoto(photo, purpose: .personalAvatar)
        await #expect(throws: ConversationAttachmentStagingError.stagingQuotaExceeded) {
            try await fixture.stager.stageNormalizedPhoto(photo, purpose: .personalAvatar)
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.stager.stageNormalizedPhoto(photo, purpose: .personalAvatar)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let asset = try #require(try await fixture.resources.localAsset(draft.localAssetID))
        let pair = try #require(asset.previews)
        for (bytes, edge) in [(pair.posterJPEG, 256), (pair.thumbnailJPEG, 128)] {
            let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
            let cg = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(cg.width == edge && cg.height == edge)
        }
        #expect(try await fixture.read(.selection(draft.localAssetID)) == pair.posterJPEG)
        #expect(try await fixture.resources.selectedLocalAssets(purpose: .personalAvatar).count == 1)
        #expect(try await fixture.resources.storageSnapshot().files.count == 1)
        try await fixture.close()
        await #expect(throws: CancellationError.self) {
            try await fixture.stager.stageNormalizedPhoto(photo, purpose: .personalAvatar)
        }
        let restored = try await OriginalResourceTestFixture(root: root, scope: fixture.scope)
        #expect(try await restored.read(.selection(draft.localAssetID)) == pair.posterJPEG)
        try await restored.close()
    }

    @Test("cancellation inside the normalized-byte publisher leaves no protected draft or temporary copy")
    func normalizedPhotoCancellationAtCopyBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "photo-original-copy-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await OriginalResourceTestFixture(root: root, protection: CancellingOriginalProtection())
        let photo = NormalizedPhoto(data: try testAvatarPNG(), format: .png)
        await #expect(throws: CancellationError.self) {
            try await fixture.stager.stageNormalizedPhoto(photo, purpose: .personalAvatar)
        }
        #expect(try await fixture.resources.selectedLocalAssets(purpose: .personalAvatar).isEmpty)
        let usage = try await fixture.resources.storageSnapshot()
        #expect(usage.files.isEmpty && usage.transferReservedBytes == 0)
        try await fixture.close()
    }

    @Test("cold reconstruction restores drafts and preserves the independent frozen upload")
    func coldRecoveryPreservesFrozenSources() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "original-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source.png"); let imageBytes = try testAvatarPNG(); try imageBytes.write(to: source)
        let fixture = try await OriginalResourceTestFixture(root: root)
        let room = RoomID(uuid: UUID()), draftRoom = RoomID(uuid: UUID())
        let kept = try await fixture.stager.stageImportedFile(at: source, purpose: .groupAvatar(room))
        let draft = try await fixture.stager.stageImportedFile(at: source, purpose: .messageDraft(draftRoom))
        let asset = try #require(try await fixture.resources.localAsset(kept.localAssetID))
        let request = try ResourceUploadRequest(operationID: .init(uuid: kept.id), mediaID: .init(uuid: kept.id), usage: .groupAvatar(room),
            contentType: asset.contentType.value, byteCount: asset.byteCount, checksum: asset.checksum, displayName: asset.displayName,
            clientImageDimensions: asset.imageDimensions, clientPreviews: asset.previews)
        let command = try GroupAvatarCommand(operationID: .init(uuid: UUID()), roomID: room, expectedRevision: 0, mutation: .set(request.mediaID))
        _ = try await fixture.store.freezeGroupAvatarUploadIntent(actorUserID: fixture.scope.accountID, command: command, uploadJobID: kept.id,
            request: request, localAssetID: kept.localAssetID)
        try await fixture.store.requestGroupAvatarRecovery(command.operationID, action: .query)
        try await fixture.close()
        await #expect(throws: CancellationError.self) { try await fixture.stager.stageImportedFile(at: source, purpose: .personalAvatar) }
        let restored = try await OriginalResourceTestFixture(root: root, scope: fixture.scope)
        #expect(try await restored.stager.selectedAttachments(purpose: .messageDraft(draftRoom)).map(\.id) == [draft.id])
        #expect(try await restored.stager.selectedAttachments(purpose: .groupAvatar(room)).isEmpty)
        #expect(try await restored.read(.upload(kept.id)) == asset.previews?.posterJPEG)
        await restored.stager.discard(draft)
        // The chat PNG differs from its square JPEG avatar, so discarding
        // the chat selection releases exactly one original.
        let cleanup = try await restored.resources.planCleanup()
        #expect(cleanup.fileIDs.count == 1)
        #expect(try await restored.resources.commitCleanup(cleanup).deletedCount == 1)
        #expect(try await restored.read(.upload(kept.id)) == asset.previews?.posterJPEG)
        #expect(try await restored.store.groupAvatarIntent(command.operationID)?.recoveryAction == .query)
        #expect(try Data(contentsOf: source) == imageBytes)
        try await restored.close()
    }

    @Test("cancellation reaches the actual protected publisher without losing the caller's source")
    func cancelAtCopyBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "original-copy-cancel-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source.bin"); try Data(repeating: 7, count: 128 * 1024).write(to: source)
        let purpose = LocalResourceAssetPurpose.messageDraft(.init(uuid: UUID()))
        let fixture = try await OriginalResourceTestFixture(root: root, protection: CancellingOriginalProtection())
        await #expect(throws: CancellationError.self) { try await fixture.stager.stageImportedFile(at: source, purpose: purpose) }
        #expect(try await fixture.resources.selectedLocalAssets(purpose: purpose).isEmpty)
        #expect(try await fixture.resources.storageSnapshot().files.isEmpty)
        #expect(try Data(contentsOf: source).count == 128 * 1024)
        try await fixture.close()
    }

    @Test("normal account close preserves originals and rejects late imports without crossing accounts")
    func closeStaging() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "original-close-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source.txt"); try Data("external source".utf8).write(to: source)
        let first = try await OriginalResourceTestFixture(root: root.appending(path: "first"))
        let second = try await OriginalResourceTestFixture(root: root.appending(path: "second"))
        let copy = try await first.stager.stageImportedFile(at: source, purpose: .messageDraft(.init(uuid: UUID())))
        let other = try await second.stager.stageImportedFile(at: source, purpose: .messageDraft(.init(uuid: UUID())))
        #expect(try await first.read(.selection(copy.localAssetID)) == Data(contentsOf: source))
        try await first.close()
        #expect(try await second.read(.selection(other.localAssetID)) == Data(contentsOf: source))
        await #expect(throws: CancellationError.self) { try await first.stager.stageImportedFile(at: source, purpose: .messageDraft(.init(uuid: UUID()))) }
        let restored = try await OriginalResourceTestFixture(root: first.scope.directory, scope: first.scope)
        #expect(try await restored.read(.selection(copy.localAssetID)) == Data(contentsOf: source))
        try await restored.close(); try await second.close()
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test("an already-cancelled importer creates no draft and retry publishes a borrowable original")
    func cancelledImport() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "original-cancel-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source.txt"); try Data("payload".utf8).write(to: source)
        let purpose = LocalResourceAssetPurpose.messageDraft(.init(uuid: UUID()))
        let fixture = try await OriginalResourceTestFixture(root: root)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.stager.stageImportedFile(at: source, purpose: purpose)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try await fixture.resources.selectedLocalAssets(purpose: purpose).isEmpty)
        let retry = try await fixture.stager.stageImportedFile(at: source, purpose: purpose)
        #expect(try await fixture.read(.selection(retry.localAssetID)) == Data(contentsOf: source))
        try await fixture.close()
    }
}

private struct CancellingOriginalProtection: ResourceFileProtectionWriting {
    func apply(_ protection: ResourceFileProtection, to file: URL) throws {
        if file.deletingLastPathComponent().lastPathComponent == "partials" { withUnsafeCurrentTask { $0?.cancel() } }
        try SystemResourceFileProtectionWriter().apply(protection, to: file)
    }
}
