import Foundation
import IMCore
import IMClientRuntime

/// One account's business resource graph. Existing library/transfer/cache services retain
/// their typed APIs and physical-close guarantees; platforms inject only their I/O adapters.
public final class ResourceService: Sendable {
    public let accountID: UserID
    public let library: ResourceCenter
    public let uploads: ResourceTransferEngine
    public let downloads: ResourceDownloadCache
    public let groupAvatars: GroupAvatarService
    private let store: GRDBLocalSyncStore
    private let lifetime: DirectoryLifetime
    public init(accountID: UserID, store: GRDBLocalSyncStore, library: ResourceCenter,
                uploads: ResourceTransferEngine, downloads: ResourceDownloadCache, groupAvatars: GroupAvatarService) {
        self.accountID = accountID; self.store = store; self.library = library
        self.uploads = uploads; self.downloads = downloads; self.groupAvatars = groupAvatars
        lifetime = .init(onClose: {
            await groupAvatars.close(); await uploads.close(); await downloads.close(); await library.close()
        })
    }
    public func prepareUpload(id: UUID, localAssetID: LocalResourceAssetID, usage: ResourceUsage) async throws -> UUID {
        try await lifetime.run { [store, library, uploads] in
            if let existing = try await store.resourceTransfer(id: id) {
                guard existing.request.usage == usage, existing.localAssetID == localAssetID else { throw ResourceJournalError.conflict }
                return existing.id
            }
            guard let asset = try await library.localAsset(localAssetID), asset.availability == .local else { throw ResourceStorageError.unavailable }
            let request = try ResourceUploadRequest(operationID: .init(uuid: id), mediaID: .init(uuid: id), usage: usage,
                contentType: asset.contentType.value, byteCount: asset.byteCount, checksum: asset.checksum,
                clientModes: [.httpPartPut, .httpPut], displayName: asset.displayName, clientImageDimensions: asset.imageDimensions,
                clientDurationMilliseconds: asset.durationMilliseconds, clientPreviews: asset.previews)
            _ = try await uploads.prepare(id: id, request: request, localAssetID: asset.id)
            return id
        }
    }
    public func send(_ intent: SendIntent, assets: [LocalResourceAssetID], messages: MessageService) async throws {
        try await lifetime.runDurableWrite { [library, uploads] in
            guard intent.attachmentJobIDs.count == assets.count else { throw ResourceJournalError.invalidRecord }
            var prepared: [ResourcePreparedUpload] = []
            for (id, localID) in zip(intent.attachmentJobIDs, assets) {
                try Task.checkCancellation()
                guard let asset = try await library.localAsset(localID), asset.availability == .local else { throw ResourceStorageError.unavailable }
                let request = try ResourceUploadRequest(operationID: .init(uuid: id), mediaID: .init(uuid: id), usage: .messageAttachment(intent.roomID),
                    contentType: asset.contentType.value, byteCount: asset.byteCount, checksum: asset.checksum,
                    clientModes: [.httpPartPut, .httpPut], displayName: asset.displayName, clientImageDimensions: asset.imageDimensions,
                    clientDurationMilliseconds: asset.durationMilliseconds, clientPreviews: asset.previews)
                prepared.append(try .init(id: id, request: request, localAssetID: localID))
            }
            try await messages.sendPreparedAttachments(intent, resources: prepared, using: uploads)
        }
    }
    public func download(_ media: MediaReference, message: MediaMessageLocation? = nil) async throws -> ResourceCachedFile {
        try await lifetime.run { [library, downloads] in
            if let message { _ = try await library.prepareMessageDownload(mediaID: media.mediaID, message: message) }
            return try await downloads.download(media, message: message)
        }
    }
    public func handoffPreparedSends() async throws {
        try await lifetime.run { [store] in
            for intent in try await store.duePreparedSendIntents() {
                try Task.checkCancellation()
                do { _ = try await store.handOffSendIntent(intent.id) }
                catch is CancellationError { throw CancellationError() }
                catch ServerTimeAnchor.Failure.unavailable { try Task.checkCancellation(); try await store.deferPreparedSendIntent(intent.id, consumeAttempt: false) }
                catch { try Task.checkCancellation(); try await store.deferPreparedSendIntent(intent.id) }
            }
        }
    }
    public func runSendPreparation() async throws {
        try await lifetime.run { [self] in
            try await withThrowingTaskGroup(of: Void.self) { tasks in
                tasks.addTask { try await self.store.runResourcePreparation(.handoff) { try await self.handoffPreparedSends() } }
                tasks.addTask { try await self.store.runResourcePreparation(.release) { try await self.uploads.releaseFinishedSources() } }
                defer { tasks.cancelAll() }
                _ = try await tasks.next()
            }
        }
    }
    public func cancelSend(_ id: UUID) async throws {
        try await lifetime.runDurableWrite { [store, uploads] in
            if try await store.preparingSendIntent(id: id) != nil {
                let cancelledUploads = try await store.cancelSendIntent(id)
                for job in cancelledUploads { try await uploads.cancel(id: job) }
            } else {
                try await store.abandonProvenUnsentSendIntent(id)
            }
            try await uploads.releaseFinishedSources()
        }
    }
    public func avatarBytes(_ grant: AvatarReadGrant) async throws -> Data {
        try await lifetime.run { [downloads] in
            try await grant.requireValid()
            guard (1...2_097_152).contains(grant.avatar.byteCount) else { throw ResourceStorageError.capacityExceeded }
            let file = try await downloads.avatar(grant)
            let lease = try await file.borrowFile()
            do {
                let bytes = try Data(contentsOf: lease.fileURL)
                try await grant.requireValid(); try Task.checkCancellation()
                guard bytes.count == grant.avatar.byteCount else { throw ResourceStorageError.integrityMismatch }
                await lease.release(); return bytes
            } catch { await lease.release(); throw error }
        }
    }
    public func close() async { await lifetime.close() }
}
