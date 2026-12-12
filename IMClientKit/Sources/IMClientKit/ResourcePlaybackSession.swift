import Foundation
import IMCore

/// The caller may only request data through this session. Paths and signed URLs
/// stay inside the account, even when AVFoundation seeks concurrently.
public actor ResourcePlaybackSession {
    public nonisolated let byteCount: Int64
    public nonisolated let invalidated: AsyncStream<Void>
    private let completion: AsyncStream<Void>.Continuation
    private let id: UUID
    private let owner: ResourceDownloadCache
    private let operations = ResourceOperationScope(limit: 16)
    private let transfer: URLSessionMediaByteTransfer
    private let mediaID: MediaID
    private let message: MediaMessageLocation
    private let generation: Data
    private let staging: ResourceTransferStaging
    private var target: ClientMediaTransferTarget
    private var refresh: Task<ClientMediaTransferTarget, Error>?
    private var closed = false

    fileprivate init(id: UUID, owner: ResourceDownloadCache, transfer: URLSessionMediaByteTransfer,
                     mediaID: MediaID, message: MediaMessageLocation, generation: Data,
                     staging: ResourceTransferStaging, target: ClientMediaTransferTarget) {
        self.id = id
        self.owner = owner
        self.transfer = transfer
        self.mediaID = mediaID
        self.message = message
        self.generation = generation
        self.staging = staging
        self.target = target
        self.byteCount = target.expectedByteCount
        (invalidated, completion) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    public func read(_ range: Range<Int64>, consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        guard !closed, range.lowerBound >= 0, range.upperBound <= byteCount else { throw RangeDownloadError.invalidRange }
        try await operations.run {
            try await self.stream(range, consume: consume)
        }
    }

    private func renew(_ previous: ClientMediaTransferTarget) async throws {
        guard !closed else { throw CancellationError() }
        if target != previous { return }
        if refresh == nil {
            refresh = Task { [owner, mediaID, message, generation] in
                try await owner.playbackTarget(mediaID: mediaID, message: message, generation: generation)
            }
        }
        guard let refresh else { throw CancellationError() }
        defer { self.refresh = nil }
        let updated = try await refresh.value
        guard !closed, updated.checksum == previous.checksum, updated.blockManifest == previous.blockManifest
        else { throw RangeDownloadError.versionChanged }
        target = updated
    }

    private func stream(_ range: Range<Int64>, consume: @Sendable (Data) async throws -> Void) async throws {
        var offset = range.lowerBound
        while offset < range.upperBound {
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            if target.expiresAt <= Date() { try await renew(target) }
            let width = ResourceBlockManifest.blockByteCount
            let end = min(range.upperBound, offset - offset % width + width)
            let interval = offset..<end
            let current = target
            do {
                try await readBlock(interval, current, consume: consume)
            } catch ClientMediaTransferError.targetExpired {
                try await renew(current)
                try await readBlock(interval, target, consume: consume)
            }
            offset = end
        }
    }

    private func readBlock(_ range: Range<Int64>, _ target: ClientMediaTransferTarget,
                           consume: @Sendable (Data) async throws -> Void) async throws {
        try await owner.waitForBackgroundRange(target: target, range: range)
        try await owner.requirePlaybackAccess(mediaID: mediaID, message: message, generation: generation, expiresAt: target.expiresAt)
        try await transfer.readVerified(target: target, destination: staging.fileURL, range: range) { bytes in
            try await self.owner.requirePlaybackAccess(mediaID: self.mediaID, message: self.message,
                                                       generation: self.generation, expiresAt: target.expiresAt)
            try Task.checkCancellation()
            try await consume(bytes)
        }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        completion.yield(())
        completion.finish()
        refresh?.cancel()
        await operations.close()
        await owner.releasePlayback(id: id, staging: staging.id)
    }

    deinit {
        completion.finish()
        if !closed {
            let owner = owner, id = id, stage = staging.id
            Task { await owner.releasePlayback(id: id, staging: stage) }
        }
    }
}

extension ResourceDownloadCache {
    public func playback(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourcePlaybackSession? {
        try requireOpen()
        guard let transfer = network.rangeTransfer else { return nil }
        let generation = try journal.currentAccessGeneration()
        let target = try await playbackTarget(mediaID: media.mediaID, message: message, generation: generation)
        guard target.blockManifest != nil else { return nil }
        let id = UUID()
        let staging = try await files.reserveSharedMedia(identity: target.checksum.value + ":" + String(target.expectedByteCount),
                                                         bytes: target.expectedByteCount)
        let session = ResourcePlaybackSession(id: id, owner: self, transfer: transfer, mediaID: media.mediaID,
            message: message, generation: generation, staging: staging, target: target)
        do {
            try requirePlaybackAccess(mediaID: media.mediaID, message: message, generation: generation, expiresAt: target.expiresAt)
            try registerPlayback(id: id, mediaID: media.mediaID, message: message) { [weak session] in
                Task { await session?.close() }
            }
            return session
        } catch {
            await session.close()
            throw error
        }
    }

    fileprivate func playbackTarget(mediaID: MediaID, message: MediaMessageLocation, generation: Data) async throws -> ClientMediaTransferTarget {
        try requirePlaybackAccess(mediaID: mediaID, message: message, generation: generation, expiresAt: .distantFuture)
        let target = try await network.authorizedTarget(mediaID: mediaID, message: message)
        try requirePlaybackAccess(mediaID: mediaID, message: message, generation: generation, expiresAt: target.expiresAt)
        let key = ResourceVariantKey(resource: .init(home: .room(message.roomID), mediaID: mediaID))
        if let descriptor = try journal.variant(key)?.descriptor {
            guard descriptor.checksum == target.checksum, descriptor.byteCount == target.expectedByteCount
            else { throw ResourceStorageError.integrityMismatch }
        }
        return try restrictNetwork(target, automatic: false)
    }

    fileprivate func releasePlayback(id: UUID, staging: UUID) async {
        unregisterPlayback(id: id)
        try? await files.releaseTransient(staging, discard: false)
    }
}
