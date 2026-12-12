import Foundation
import IMCore

/// The URL is a cache hint. Every decoder, player and export must borrow its
/// own lease; a copied handle is not a second file-lifetime claim.
public final class ResourceCachedFile: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let mediaID: MediaID
    public let fileURL: URL
    private let owner: ResourceDownloadCache
    fileprivate init(id: UUID, mediaID: MediaID, fileURL: URL, owner: ResourceDownloadCache) {
        self.id = id; self.mediaID = mediaID; self.fileURL = fileURL; self.owner = owner
    }
    public func borrowFile() async throws -> ResourceFileLease { try await owner.borrow(id) }
    public static func == (lhs: ResourceCachedFile, rhs: ResourceCachedFile) -> Bool { lhs.id == rhs.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
    deinit {
        let owner = owner, id = id
        Task { await owner.releaseHandle(id) }
    }
}

/// A confirmed local source needs no network plan. This is a presence hint,
/// not a lease. Borrowing still verifies the file and current visibility.
public enum ResourceOriginalAvailability: Equatable, Sendable {
    case missing, needsAuthorization, authorized
}

/// Account-local cache. Authorization is per caller; only verified byte work
/// merges across callers. Resource files and runtime borrows have one owner.
public actor ResourceDownloadCache {
    private struct AdmissionReady: Error { let ticket: UUID? }
    private struct CapacityWaiter {
        let key: String
        let priority: NetworkWorkPriority
        let enqueuedAt: TimeInterval
        let continuation: AsyncStream<Void>.Continuation
    }
    // Only the remote transfer plan has an expiry. A nil deadline represents
    // a published file with a locally confirmed, revocable business source.
    private enum ReadAuthority: Sendable { case message(Date?), favorite(UUID, Date?), avatar(AvatarReadGrant) }
    private struct Grant {
        let mediaID: MediaID
        let fileID: LocalResourceFileID
        let checksum: ResourceChecksum
        let bytes: Int64
        let message: MediaMessageLocation?
        let authority: ReadAuthority
        var deadline: Date? {
            switch authority {
            case .message(let date), .favorite(_, let date): date
            case .avatar: nil
            }
        }
        var favoriteID: UUID? { if case .favorite(let id, _) = authority { id } else { nil } }
        var expired: Bool { deadline.map { $0 <= Date() } ?? false }
        var key: ReadKey? {
            if let favoriteID { return .init(favoriteID: favoriteID, mediaID: mediaID) }
            return message.map { .init(message: $0, mediaID: mediaID, size: previewSize) }
        }
        func requireLocalAccess(_ journal: ResourceFileJournal) throws {
            switch authority {
            case .message: try journal.requireMessageAccess(message, mediaID: mediaID, requireVisible: deadline == nil)
            case .favorite(let id, _): try journal.requireFavoriteAccess(id, mediaID: mediaID, bytes: bytes)
            case .avatar: break
            }
        }
        var previewSize: MediaImagePreviewSize? = nil
        let generation: Data
        let family: String
        let identity: String
    }
    private enum DownloadPurpose: Sendable {
        case original, rendition, favorite(UUID)
        var transient: Bool { if case .original = self { false } else { true } }
    }
    private struct DownloadFlight {
        let operation: SharedOperation<LocalResourceFileID>
        let demand: ByteTransferDemand
        let transient: Bool
        var users = 0
        var publication: ResourceFileLease?
        var finished = false
        var cancelling = false
        var requiresFreshAuthorization = false
        var jobID: UUID?
    }
    private struct DownloadUse: Sendable {
        let fileID: LocalResourceFileID
        let lease: ResourceFileLease
        var requiresFreshAuthorization = false
    }
    let files: ResourceFileStore
    let journal: ResourceFileJournal
    let network: ClientMediaDownloadService
    private let progress: ResourceTransferProgressHub
    private let automaticNetwork: ResourceAutomaticNetworkSource
    private let recoveryNow: @Sendable () -> Date
    private var automaticConditions = ResourceAutomaticNetworkConditions.unavailable
    private var recoveryGeneration: UUID?
    private let operations = ResourceOperationScope(limit: 16)
    private let recoveryOperations = ResourceOperationScope(limit: 2)
    private let recoveryActivity = ResourceOperationScope(limit: 1)
    private var background: BackgroundDownloadCoordinator?
    private var flights: [String: DownloadFlight] = [:]
    private var finishedFlightWaiters: [String: [UUID: AsyncStream<Void>.Continuation]] = [:]
    private var capacityWaiters: [UUID: CapacityWaiter] = [:]
    private var capacityOrder: [UUID] = []
    private var capacityReservations: [UUID: String] = [:]
    private var resumedDownloads: [UUID: SharedOperation<Void>] = [:]
    private var recoveryRunning = false
    private var recoveryFailure: (any Error)?
    private var recoveryWake: AsyncStream<Void>.Continuation?
    private var grants: [UUID: Grant] = [:]
    private struct ReadKey: Hashable {
        enum Source: Hashable { case message(MediaMessageLocation), favorite(UUID) }
        let source: Source
        let mediaID: MediaID
        let size: MediaImagePreviewSize?

        init(message: MediaMessageLocation, mediaID: MediaID, size: MediaImagePreviewSize?) {
            source = .message(message); self.mediaID = mediaID; self.size = size
        }
        init(favoriteID: UUID, mediaID: MediaID) {
            source = .favorite(favoriteID); self.mediaID = mediaID; size = nil
        }
    }
    // Bounded account-session authorization metadata, never provider URLs or
    // retained handles. Reusing it still checks local access and file integrity.
    private struct ReadAuthorization {
        let grant: Grant
        let fileURL: URL // Local cache hint only; borrowing still verifies bytes.
    }
    private var authorizations: [ReadKey: ReadAuthorization] = [:]
    private var authorizationRecency: [ReadKey] = []
    private var revisions: [MediaID: UUID] = [:]
    private var mediaUsers: [MediaID: Int] = [:]
    private var identities: [String: String] = [:]
    private var avatarVersions: [String: Int64] = [:]
    private var identityUsers: [String: Int] = [:]
    private var playbackCancellations: [UUID: (mediaID: MediaID, message: MediaMessageLocation, cancel: @Sendable () -> Void)] = [:]
    private var closed = false
    private let foregroundOwner = UUID()

    init(files: ResourceFileStore, journal: ResourceFileJournal, network: ClientMediaDownloadService, progress: ResourceTransferProgressHub,
         background: BackgroundDownloadCoordinator? = nil, automaticNetwork: ResourceAutomaticNetworkSource = .system, recoveryNow: @escaping @Sendable () -> Date = Date.init) throws {
        self.files = files; self.journal = journal; self.network = network
        self.progress = progress
        self.background = background; self.automaticNetwork = automaticNetwork; self.recoveryNow = recoveryNow
        try journal.recoverForegroundDownloads(owner: foregroundOwner)
        try journal.recoverBackgroundResumeOwners(owner: foregroundOwner)
    }

    public func download(_ media: MediaReference, message: MediaMessageLocation? = nil) async throws -> ResourceCachedFile {
        try requireOpen()
        let context = try journal.activeMessageDownload(mediaID: media.mediaID, message: message).map {
            ResourceTransferWaitContext(transfer: .download($0), hub: progress)
        }
        return try await ResourceTransferWaitScope.$context.withValue(context) {
            try await operations.run { try await self.performDownload(media, message: message) }
        }
    }

    public func downloadFavorite(_ media: MediaReference, favoriteID: UUID) async throws -> ResourceCachedFile {
        try await operations.run { try await self.performFavorite(media.mediaID, favoriteID: favoriteID) }
    }

    /// A change to another message may rotate the account generation. Rebuild
    /// from the exact current source instead of refreshing a signed URL.
    private func localGrant(_ key: ReadKey, generation: Data) throws -> Grant? {
        switch key.source {
        case .message(let location):
            guard let record = try journal.localMessageFile(mediaID: key.mediaID, message: location, size: key.size) else { return nil }
            return Self.localGrant(key, file: record, generation: generation)
        case .favorite(let id):
            guard let record = try journal.localFavoriteFile(mediaID: key.mediaID, favoriteID: id) else { return nil }
            return Self.localGrant(key, file: record, generation: generation)
        }
    }

    private static func localGrant(_ key: ReadKey, file: ResourceFileRecord, generation: Data) -> Grant {
        let family: String, authority: ReadAuthority, message: MediaMessageLocation?
        switch key.source {
        case .message(let location):
            family = key.size.map { ResourceFileJournal.previewFamily(mediaID: key.mediaID, roomID: location.roomID, size: $0) }
                ?? ResourceFileJournal.messageDownloadFamily(mediaID: key.mediaID, roomID: location.roomID)
            authority = .message(nil)
            message = location
        case .favorite(let id):
            family = ResourceFileJournal.favoriteFamily(mediaID: key.mediaID, favoriteID: id)
            authority = .favorite(id, nil)
            message = nil
        }
        return Grant(mediaID: key.mediaID, fileID: file.id, checksum: file.checksum, bytes: file.byteCount,
                     message: message, authority: authority, previewSize: key.size, generation: generation,
                     family: family, identity: "\(family):\(file.checksum.value):\(file.byteCount)")
    }

    private func readGrant(_ key: ReadKey, generation: Data) throws -> Grant? {
        if let grant = authorizations[key]?.grant, grant.generation == generation, !grant.expired,
           identities[grant.family] == nil || identities[grant.family] == grant.identity {
            try grant.requireLocalAccess(journal)
            return grant
        }
        return try localGrant(key, generation: generation)
    }

    private struct LocalRead {
        let file: ResourceCachedFile
        let lease: ResourceFileLease?
        let size: MediaImagePreviewSize?
    }

    private func reopenAuthorizedFile(_ key: ReadKey) async throws -> ResourceCachedFile? {
        try await openLocal(key, borrow: false)?.file
    }

    private func openLocal(_ key: ReadKey, borrow: Bool) async throws -> LocalRead? {
        guard let grant = try readGrant(key, generation: journal.currentAccessGeneration()) else { return nil }
        return try await openLocal(key, grant: grant, borrow: borrow)
    }

    private func openLocal(_ key: ReadKey, grant: Grant, borrow: Bool) async throws -> LocalRead? {
        let revision = revisions[key.mediaID]
        let url: URL, lease: ResourceFileLease?
        do {
            if borrow {
                let acquired = try await files.borrowVerified(id: grant.fileID, checksum: grant.checksum, bytes: grant.bytes)
                url = acquired.fileURL
                lease = acquired
            } else {
                url = try await files.verifiedFile(id: grant.fileID, checksum: grant.checksum, bytes: grant.bytes)
                lease = nil
            }
        } catch {
            switch error {
            case ResourceStorageError.unavailable, ResourceStorageError.integrityMismatch, ResourceStorageError.unsafeFile: break
            case let cocoa as CocoaError where cocoa.code == .fileReadNoSuchFile: break
            default: throw error
            }
            // A missing or invalid file cannot seed previously decoded pixels.
            // Keep any replacement installed while verification was suspended.
            if authorizations[key]?.grant.fileID == grant.fileID {
                authorizations[key] = nil
                authorizationRecency.removeAll { $0 == key }
            }
            return nil
        }
        do {
            let file = try await finishLocalRead(key, grant: grant, revision: revision, url: url)
            return .init(file: file, lease: lease, size: key.size)
        } catch {
            await lease?.release()
            throw error
        }
    }

    private func finishLocalRead(_ key: ReadKey, grant: Grant, revision: UUID?, url: URL) async throws -> ResourceCachedFile {
        let generation = grant.generation
        try requireOpen()
        try grant.requireLocalAccess(journal)
        guard generation == (try journal.currentAccessGeneration()), revision == revisions[key.mediaID],
              identities[grant.family] == nil || identities[grant.family] == grant.identity
        else { throw ResourceStorageError.unavailable }
        // An upload, another owner or a completed job may have published the
        // original before this family was linked. Repair its accounting once.
        if let message = grant.message, grant.previewSize == nil,
           try journal.cacheFile(identity: grant.identity) != grant.fileID {
            let variant = try ResourceVariantDescriptor(key: .init(resource: .init(home: .room(message.roomID), mediaID: key.mediaID)),
                                                        checksum: grant.checksum, byteCount: grant.bytes)
            identities[grant.family] = grant.identity
            identityUsers[grant.family, default: 0] += 1
            defer { finishIdentity(grant.family) }
            try await bind(identity: grant.identity, family: grant.family, mediaID: key.mediaID, fileID: grant.fileID, variant: variant)
            try grant.requireLocalAccess(journal)
            guard generation == (try journal.currentAccessGeneration()), revision == revisions[key.mediaID]
            else { throw ResourceStorageError.unavailable }
        }
        guard grants.count < 256 else { throw ResourceStorageError.capacityExceeded }
        identities[grant.family] = grant.identity
        let id = UUID(); grants[id] = grant
        rememberAuthorization(grant, fileURL: url, key: key)
        return .init(id: id, mediaID: key.mediaID, fileURL: url, owner: self)
    }

    private func performFavorite(_ mediaID: MediaID, favoriteID: UUID) async throws -> ResourceCachedFile {
        try requireOpen()
        mediaUsers[mediaID, default: 0] += 1
        defer { finishMedia(mediaID) }
        let key = ReadKey(favoriteID: favoriteID, mediaID: mediaID)
        try journal.requireFavoriteAccess(favoriteID, mediaID: mediaID)
        if let local = try await reopenAuthorizedFile(key) { return local }
        var ticket: UUID?
        defer { releaseCapacity(ticket) }
        let revision = revisions[mediaID]
        let family = ResourceFileJournal.favoriteFamily(mediaID: mediaID, favoriteID: favoriteID)
        identityUsers[family, default: 0] += 1
        defer { finishIdentity(family) }
        while true {
            try requireOpen()
            try journal.requireFavoriteAccess(favoriteID, mediaID: mediaID)
            var generation = try journal.currentAccessGeneration()
            var target = try restrictNetwork(await network.authorizedFavoriteTarget(mediaID: mediaID, favoriteID: favoriteID), automatic: false)
            let bytes = target.expectedByteCount
            try journal.requireFavoriteAccess(favoriteID, mediaID: mediaID, bytes: bytes)
            guard generation == (try journal.currentAccessGeneration()), revision == revisions[mediaID] else { throw ResourceStorageError.unavailable }
            let identity = "\(family):\(target.checksum.value):\(bytes)"
            identities[family] = identity
            // Keep a cold OS publisher free to reclaim its receipt instead
            // of making it join a favorite waiting on that same receipt.
            let contentKey = target.checksum.value + ":" + String(bytes)
            if flights[contentKey] == nil, target.blockManifest != nil {
                try await waitForBackgroundRange(target: target, range: 0..<bytes)
                try requireOpen()
                try journal.requireFavoriteAccess(favoriteID, mediaID: mediaID, bytes: bytes)
                guard generation == (try journal.currentAccessGeneration()), revision == revisions[mediaID] else {
                    throw ResourceStorageError.unavailable
                }
            }
            let use: DownloadUse
            do {
                // The favorite is a separate grant. It can share verified bytes
                // but cannot create or resume a job authorized by a message.
                use = try await fetch(identity: identity, mediaID: mediaID, message: nil, target: target,
                                      purpose: .favorite(favoriteID), allowBackground: false, ticket: ticket)
            } catch let admission as AdmissionReady {
                releaseCapacity(ticket); ticket = admission.ticket
                continue
            }
            do {
                try requireOpen()
                try journal.requireFavoriteAccess(favoriteID, mediaID: mediaID, bytes: bytes)
                let current = try journal.currentAccessGeneration()
                if use.requiresFreshAuthorization || generation != current || target.expiresAt <= Date() {
                    generation = current
                    let fresh = try await network.authorizedFavoriteTarget(mediaID: mediaID, favoriteID: favoriteID)
                    guard fresh.expectedByteCount == bytes, fresh.checksum == target.checksum else { throw ResourceStorageError.unavailable }
                    target = fresh
                }
                try await bind(identity: identity, family: family, mediaID: mediaID, fileID: use.fileID, variant: nil)
                try journal.requireFavoriteAccess(favoriteID, mediaID: mediaID, bytes: bytes)
                guard generation == (try journal.currentAccessGeneration()), revision == revisions[mediaID],
                      target.expiresAt > Date() else { throw ResourceStorageError.unavailable }
                guard grants.count < 256 else { throw ResourceStorageError.capacityExceeded }
                let id = UUID(), url = use.lease.fileURL
                let grant = Grant(mediaID: mediaID, fileID: use.fileID, checksum: target.checksum, bytes: bytes, message: nil,
                                  authority: .favorite(favoriteID, target.expiresAt), generation: generation, family: family, identity: identity)
                grants[id] = grant
                rememberAuthorization(grant, fileURL: url, key: key)
                await use.lease.release()
                return .init(id: id, mediaID: mediaID, fileURL: url, owner: self)
            } catch { await use.lease.release(); throw error }
        }
    }

    public func avatar(_ authorization: AvatarReadGrant) async throws -> ResourceCachedFile {
        try await operations.run { try await self.performAvatar(authorization) }
    }

    /// Prefer a confirmed local source. Never starts a byte transfer or
    /// creates a job on a cache miss. The lease protects decoding from cleanup.
    public func borrowCached(_ media: MediaReference, message: MediaMessageLocation?) async throws -> ResourceFileLease? {
        try await operations.run(onCancelledValue: { await $0?.release() }) {
            try await self.performBorrowCached(media, message: message)
        }
    }

    /// Recover a normal authorized handle to verified local bytes. A miss never
    /// creates a download demand or transfers bytes; every later use still borrows.
    public func cachedFile(_ media: MediaReference, message: MediaMessageLocation?) async throws -> ResourceCachedFile? {
        try await operations.run { try await self.performCachedFile(media, message: message) }
    }

    /// A local-only original lookup for display or playback. No job or remote
    /// request is created if either the source or the verified file is absent.
    public func localFile(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourceCachedFile? {
        try await operations.run { try await self.localMessageRead(media, message: message, size: nil, borrow: false)?.file }
    }

    /// Purely local. The returned lease already protects the verified bytes;
    /// release it after use, without borrowing the file a second time.
    public func borrowLocalFile(_ media: MediaReference, message: MediaMessageLocation) async throws
        -> (file: ResourceCachedFile, lease: ResourceFileLease)? {
        try await operations.run(onCancelledValue: { await $0?.lease.release() }) {
            guard let read = try await self.localMessageRead(media, message: message, size: nil, borrow: true),
                  let lease = read.lease else { return nil }
            return (read.file, lease)
        }
    }

    private func localMessageRead(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize?,
                                  acceptAlternateSize: Bool = false, borrow: Bool) async throws -> LocalRead? {
        try requireOpen()
        mediaUsers[media.mediaID, default: 0] += 1
        defer { finishMedia(media.mediaID) }
        let preferred = ReadKey(message: message, mediaID: media.mediaID, size: size)
        guard let size, acceptAlternateSize else { return try await openLocal(preferred, borrow: borrow) }
        let other: MediaImagePreviewSize = size == .large ? .thumbnail : .large
        let fallback = ReadKey(message: message, mediaID: media.mediaID, size: other)
        if authorizations[preferred] == nil, authorizations[fallback] == nil {
            guard let selected = try journal.localPreview(mediaID: media.mediaID, message: message, preferred: size, alternate: other)
            else { return nil }
            let key = selected.size == size ? preferred : fallback
            let grant = Self.localGrant(key, file: selected.file, generation: selected.generation)
            let result = try await openLocal(key, grant: grant, borrow: borrow)
            // If the preferred file is gone or corrupt, the other size may
            // still be intact. Never try a broken fallback a second time.
            if result != nil || key == fallback { return result }
        } else if let read = try await openLocal(preferred, borrow: borrow) { return read }
        try requireOpen()
        return try await openLocal(fallback, borrow: borrow)
    }

    public func originalAvailability(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourceOriginalAvailability {
        try requireOpen()
        try journal.requireMessageAccess(message, mediaID: media.mediaID)
        guard let record = try await localOriginal(media.mediaID, message: message) else { return .missing }
        try requireOpen()
        try journal.requireMessageAccess(message, mediaID: media.mediaID)
        let key = ReadKey(message: message, mediaID: media.mediaID, size: nil)
        return try validGrant(for: key, generation: journal.currentAccessGeneration(), record: record) == nil
            ? .needsAuthorization : .authorized
    }

    private func localOriginal(_ mediaID: MediaID, message: MediaMessageLocation?) async throws -> ResourceFileRecord? {
        let file: ResourceFileRecord?
        if let message {
            let key = ResourceVariantKey(resource: .init(home: .room(message.roomID), mediaID: mediaID))
            guard let original = try journal.variant(key)?.descriptor else { return nil }
            file = try journal.matchingFile(checksum: original.checksum, byteCount: original.byteCount)
        } else {
            file = try journal.cachedOriginalWithoutMessage(mediaID: mediaID)
        }
        guard let file, try await files.hasPublishedBytes(file) else { return nil }
        return file
    }

    private func validGrant(for key: ReadKey, generation: Data, record: ResourceFileRecord) throws -> Grant? {
        guard let grant = try readGrant(key, generation: generation), grant.fileID == record.id,
              grant.checksum == record.checksum, grant.bytes == record.byteCount,
              identities[grant.family] == nil || identities[grant.family] == grant.identity else { return nil }
        return grant
    }

    private func performCachedFile(_ media: MediaReference, message: MediaMessageLocation?) async throws -> ResourceCachedFile? {
        guard let read = try await acquireCachedRead(media, message: message) else { return nil }
        do {
            guard grants.count < 256 else { throw ResourceStorageError.capacityExceeded }
            let id = UUID()
            identities[read.grant.family] = read.grant.identity
            grants[id] = read.grant
            let file = ResourceCachedFile(id: id, mediaID: media.mediaID, fileURL: read.lease.fileURL, owner: self)
            await read.lease.release()
            return file
        } catch { await read.lease.release(); throw error }
    }

    private func performBorrowCached(_ media: MediaReference, message: MediaMessageLocation?) async throws -> ResourceFileLease? {
        try await acquireCachedRead(media, message: message)?.lease
    }

    private func acquireCachedRead(_ media: MediaReference, message: MediaMessageLocation?) async throws -> (grant: Grant, lease: ResourceFileLease)? {
        try requireOpen()
        mediaUsers[media.mediaID, default: 0] += 1
        defer { finishMedia(media.mediaID) }
        let revision = revisions[media.mediaID]
        try journal.requireMessageAccess(message, mediaID: media.mediaID)
        guard let file = try await localOriginal(media.mediaID, message: message) else { return nil }
        try requireOpen()
        guard revisions[media.mediaID] == revision else { throw CancellationError() }
        try journal.requireMessageAccess(message, mediaID: media.mediaID)
        let generation = try journal.currentAccessGeneration()
        let key = message.map { ReadKey(message: $0, mediaID: media.mediaID, size: nil) }
        let grant: Grant
        if let key, let previous = try validGrant(for: key, generation: generation, record: file) {
            grant = previous
        } else {
            let target = try await network.authorizedTarget(mediaID: media.mediaID, message: message)
            try requireOpen()
            guard target.preview == nil, file.checksum == target.checksum, file.byteCount == target.expectedByteCount
            else { throw ResourceStorageError.integrityMismatch }
            let family = ResourceFileJournal.messageDownloadFamily(mediaID: media.mediaID, roomID: message?.roomID)
            grant = .init(mediaID: media.mediaID, fileID: file.id, checksum: file.checksum, bytes: file.byteCount,
                message: message, authority: .message(target.expiresAt), generation: generation, family: family,
                identity: "\(family):\(file.checksum.value):\(file.byteCount)")
        }
        guard generation == (try journal.currentAccessGeneration()), revision == revisions[media.mediaID] else {
            throw ResourceStorageError.unavailable
        }
        let lease = try await files.borrowVerified(id: file.id, checksum: file.checksum, bytes: file.byteCount)
        do {
            try requireOpen()
            try grant.requireLocalAccess(journal)
            guard generation == (try journal.currentAccessGeneration()), revision == revisions[media.mediaID],
                  !grant.expired else { throw ResourceStorageError.unavailable }
            if let key { rememberAuthorization(grant, fileURL: lease.fileURL, key: key) }
            return (grant, lease)
        } catch { await lease.release(); throw error }
    }

    public func attachBackgroundDownloads(_ value: BackgroundDownloadCoordinator) {
        guard !closed else { return }; background = value
    }

    private func performDownload(_ media: MediaReference, message: MediaMessageLocation?, resuming: ResourceDownloadResume? = nil) async throws -> ResourceCachedFile {
        mediaUsers[media.mediaID, default: 0] += 1
        defer { finishMedia(media.mediaID) }
        if resuming == nil, let message,
           try journal.activeMessageDownload(mediaID: media.mediaID, message: message) == nil,
           let cached = try await reopenAuthorizedFile(.init(message: message, mediaID: media.mediaID, size: nil)) {
            return cached
        }
        var ticket: UUID?
        defer { releaseCapacity(ticket) }
        while true {
            try requireOpen()
            do { return try await performDownloadAttempt(media, message: message, resuming: resuming, ticket: ticket) }
            catch let admission as AdmissionReady {
                releaseCapacity(ticket)
                ticket = admission.ticket
            }
        }
    }

    private func performDownloadAttempt(_ media: MediaReference, message: MediaMessageLocation?, resuming: ResourceDownloadResume?, ticket: UUID?) async throws -> ResourceCachedFile {
        try requireOpen()
        try journal.requireMessageAccess(message, mediaID: media.mediaID)
        let revision = revisions[media.mediaID]
        var generation = try journal.currentAccessGeneration()
        var target = try await network.authorizedTarget(mediaID: media.mediaID, message: message)
        let automatic = resuming?.priority == .background || NetworkWorkScope.context?.priority == .background
        if automatic { try journal.requireAutomaticDownloadAllowed(mediaID: media.mediaID, message: message, target: target) }
        target = try restrictNetwork(target, automatic: automatic)
        try requireOpen()
        if let resuming {
            guard resuming.mediaID == media.mediaID, resuming.message == message,
                  resuming.bytes.map({ $0 == target.expectedByteCount }) ?? true, resuming.checksum.map({ $0 == target.checksum }) ?? true else { throw ResourceStorageError.integrityMismatch }
            if resuming.transport == .background {
                guard background != nil, target.backgroundDownloadAuthorization != nil else { throw ResourceStorageError.unavailable }
            }
        }
        let hasForegroundDemand = try journal.resolveDownloadDemand(mediaID: media.mediaID, message: message, bytes: target.expectedByteCount, checksum: target.checksum)
        let family = ResourceFileJournal.messageDownloadFamily(mediaID: media.mediaID, roomID: message?.roomID)
        let identity = "\(family):\(target.checksum.value):\(target.expectedByteCount)"
        identities[family] = identity
        identityUsers[family, default: 0] += 1
        defer { finishIdentity(family) }
        let use = try await fetch(identity: identity, mediaID: media.mediaID, message: message, target: target,
            allowBackground: resuming?.transport != .foreground && !hasForegroundDemand, restoringNativeJobID: resuming?.transport == .background ? resuming?.id : nil,
            ticket: ticket)
        do {
            let fileID = use.fileID
            try requireOpen()
            guard revisions[media.mediaID] == revision else { throw CancellationError() }
            // A membership/edit change while bytes were in flight needs fresh
            // authority, while another authorized caller can keep using the blob.
            let currentGeneration = try journal.currentAccessGeneration()
            if use.requiresFreshAuthorization || generation != currentGeneration || target.expiresAt <= Date() {
                generation = try journal.currentAccessGeneration()
                let fresh = try await network.authorizedTarget(mediaID: media.mediaID, message: message)
                guard fresh.checksum == target.checksum, fresh.expectedByteCount == target.expectedByteCount else { throw ResourceStorageError.unavailable }
                target = fresh
            }
            try requireOpen()
            try journal.requireMessageAccess(message, mediaID: media.mediaID)
            guard generation == (try journal.currentAccessGeneration()), target.expiresAt > Date(), revisions[media.mediaID] == revision else { throw ResourceStorageError.unavailable }
            let variant = try message.map { try ResourceVariantDescriptor(key: .init(resource: .init(home: .room($0.roomID), mediaID: media.mediaID)),
                checksum: target.checksum, byteCount: target.expectedByteCount) }
            try await bind(identity: identity, family: family, mediaID: media.mediaID, fileID: fileID, variant: variant)
            try journal.completeResolvedMessageDemand(mediaID: media.mediaID, message: message, fileID: fileID, owner: foregroundOwner)
            if let resuming {
                if resuming.transport == .background {
                    guard let background else { throw ResourceStorageError.unavailable }
                    try await background.didUseVerifiedCache(jobID: resuming.id, fileID: fileID, checksum: target.checksum, bytes: target.expectedByteCount)
                }
                try journal.completeResumedDownload(resuming, owner: foregroundOwner, fileID: fileID)
            }
            let result = try handle(fileID: fileID, lease: use.lease, mediaID: media.mediaID, message: message, target: target,
                generation: generation, family: family, identity: identity)
            await use.lease.release()
            return result
        } catch { await use.lease.release(); throw error }
    }

    private func performAvatar(_ authorization: AvatarReadGrant) async throws -> ResourceCachedFile {
        let mediaID = authorization.avatar.mediaID
        mediaUsers[mediaID, default: 0] += 1
        defer { finishMedia(mediaID) }
        let generation = try journal.currentAccessGeneration(), revision = revisions[mediaID]
        var ticket: UUID?
        defer { releaseCapacity(ticket) }
        while true {
            try requireOpen(); try await authorization.requireValid()
            guard generation == (try journal.currentAccessGeneration()), revision == revisions[mediaID] else { throw ResourceStorageError.unavailable }
            do { return try await performAvatarAttempt(authorization, ticket: ticket) }
            catch let admission as AdmissionReady {
                releaseCapacity(ticket); ticket = admission.ticket
            }
        }
    }

    private func performAvatarAttempt(_ authorization: AvatarReadGrant, ticket: UUID?) async throws -> ResourceCachedFile {
        try requireOpen(); try await authorization.requireValid()
        let access = authorization.avatar
        let generation = try journal.currentAccessGeneration(), revision = revisions[access.mediaID]
        let homeColumns = GRDBLocalSyncStore.resourceHomeColumns(authorization.home)
        let family = "avatar:\(homeColumns.kind):\(homeColumns.id):\(access.mediaID.rawValue):\(access.variantID.rawValue)"
        guard access.version >= avatarVersions[family, default: 0] else { throw ResourceStorageError.unavailable }
        avatarVersions[family] = access.version
        let identity = "\(family):\(access.version):\(access.checksum.value)"
        identities[family] = identity
        identityUsers[family, default: 0] += 1
        defer { finishIdentity(family) }
        let use: DownloadUse
        // A warm file needs current display authority, not a live object URL.
        if let matching = try journal.matchingFile(checksum: access.checksum, byteCount: access.byteCount),
           let lease = try? await files.borrowVerified(id: matching.id, checksum: access.checksum, bytes: access.byteCount) {
            use = .init(fileID: matching.id, lease: lease)
        } else {
            let plan = try authorization.downloadPlan()
            let target = try restrictNetwork(ClientMediaTransferTarget(downloadPlan: plan), automatic: NetworkWorkScope.context?.priority == .background)
            use = try await fetch(identity: identity, mediaID: access.mediaID, message: nil, target: target, purpose: .rendition, ticket: ticket)
        }
        do {
            let fileID = use.fileID
            try requireOpen(); try await authorization.requireValid()
            guard generation == (try journal.currentAccessGeneration()), revision == revisions[access.mediaID] else { throw ResourceStorageError.unavailable }
            let variant = try ResourceVariantDescriptor(key: .init(resource: .init(home: authorization.home, mediaID: access.mediaID),
                rendition: .derived(id: access.variantID, version: .init(access.version))), checksum: access.checksum, byteCount: access.byteCount)
            try await bind(identity: identity, family: family, mediaID: access.mediaID, fileID: fileID, variant: variant)
            let result = try await avatarHandle(fileID: fileID, lease: use.lease, authorization: authorization, generation: generation, family: family, identity: identity)
            await use.lease.release()
            return result
        } catch { await use.lease.release(); throw error }
    }

    private func avatarHandle(fileID: LocalResourceFileID, lease: ResourceFileLease, authorization: AvatarReadGrant,
                              generation: Data, family: String, identity: String) async throws -> ResourceCachedFile {
        let avatar = authorization.avatar
        guard grants.count < 256 else { throw ResourceStorageError.capacityExceeded }
        let url = lease.fileURL
        try await authorization.requireValid(); try requireOpen()
        guard generation == (try journal.currentAccessGeneration()), identities[family] == identity else { throw ResourceStorageError.unavailable }
        let id = UUID()
        grants[id] = .init(mediaID: avatar.mediaID, fileID: fileID, checksum: avatar.checksum, bytes: avatar.byteCount,
            message: nil, authority: .avatar(authorization), generation: generation, family: family, identity: identity)
        return .init(id: id, mediaID: avatar.mediaID, fileURL: url, owner: self)
    }

    /// Visible image rows request only the bounded server rendition. Original
    /// download demands remain separate and are never completed by a preview.
    public func imagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize = .thumbnail,
                             acceptAlternateSize: Bool = false) async throws -> ResourceCachedFile {
        try await operations.run {
            try await self.performImagePreview(media, message: message, size: size, acceptAlternateSize: acceptAlternateSize)
        }
    }

    /// For a display surface any already published preview is preferable to
    /// a network request. Keep the returned file bound to its actual rendition.
    public func localImagePreview(_ media: MediaReference, message: MediaMessageLocation,
                                  size: MediaImagePreviewSize) async throws -> ResourceCachedFile? {
        try await operations.run {
            try await self.localMessageRead(media, message: message, size: size, acceptAlternateSize: true, borrow: false)?.file
        }
    }

    /// Atomically acquire the actual local rendition and its first decoding
    /// lease. A miss never requests a remote plan or starts a transfer.
    public func borrowLocalImagePreview(_ media: MediaReference, message: MediaMessageLocation,
                                        size: MediaImagePreviewSize, acceptAlternateSize: Bool = true) async throws
        -> (file: ResourceCachedFile, lease: ResourceFileLease, size: MediaImagePreviewSize)? {
        try await operations.run(onCancelledValue: { await $0?.lease.release() }) {
            guard let read = try await self.localMessageRead(media, message: message, size: size,
                                                            acceptAlternateSize: acceptAlternateSize, borrow: true),
                  let lease = read.lease, let actual = read.size else { return nil }
            return (read.file, lease, actual)
        }
    }

    /// Look up a warm handle for already decoded pixels and recheck its source.
    /// A miss never resolves a target, verifies a file, waits for admission or
    /// starts a transfer. This handle still requires borrowing before file I/O.
    public func cachedImagePreview(_ media: MediaReference, message: MediaMessageLocation,
                                   size: MediaImagePreviewSize = .thumbnail) throws -> ResourceCachedFile? {
        try requireOpen(); try Task.checkCancellation()
        let key = ReadKey(message: message, mediaID: media.mediaID, size: size)
        guard let cached = authorizations[key] else { return nil }
        guard let grant = try readGrant(key, generation: journal.currentAccessGeneration()),
              grant.fileID == cached.grant.fileID, grant.identity == cached.grant.identity,
              identities[grant.family] == nil || identities[grant.family] == grant.identity else { return nil }
        guard grants.count < 256 else { return nil }
        identities[grant.family] = grant.identity
        let id = UUID(); grants[id] = grant
        rememberAuthorization(grant, fileURL: cached.fileURL, key: key)
        return .init(id: id, mediaID: media.mediaID, fileURL: cached.fileURL, owner: self)
    }

    private func performImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize,
                                     acceptAlternateSize: Bool) async throws -> ResourceCachedFile {
        if let local = try await localMessageRead(media, message: message, size: size, acceptAlternateSize: acceptAlternateSize, borrow: false) {
            return local.file
        }
        mediaUsers[media.mediaID, default: 0] += 1
        defer { finishMedia(media.mediaID) }
        var ticket: UUID?
        defer { releaseCapacity(ticket) }
        while true {
            try requireOpen()
            try journal.requireMessageAccess(message, mediaID: media.mediaID)
            let generation = try journal.currentAccessGeneration(), revision = revisions[media.mediaID]
            let target = try restrictNetwork(await network.imagePreviewTarget(mediaID: media.mediaID, message: message, size: size), automatic: false)
            guard let variant = target.preview, variant.key.resource == .init(home: .room(message.roomID), mediaID: media.mediaID),
                  target.expectedByteCount <= 2 * 1_024 * 1_024 else { throw ResourceStorageError.integrityMismatch }
            let family = ResourceFileJournal.previewFamily(mediaID: media.mediaID, roomID: message.roomID, size: size)
            let identity = "\(family):\(target.checksum.value):\(target.expectedByteCount)"
            identities[family] = identity
            identityUsers[family, default: 0] += 1
            do {
                let use = try await fetch(identity: identity, mediaID: media.mediaID, message: message, target: target, purpose: .rendition, ticket: ticket)
                do {
                    try requireOpen()
                    try journal.requireMessageAccess(message, mediaID: media.mediaID)
                    guard generation == (try journal.currentAccessGeneration()), revision == revisions[media.mediaID], target.expiresAt > Date()
                    else { throw ResourceStorageError.unavailable }
                    try await bind(identity: identity, family: family, mediaID: media.mediaID, fileID: use.fileID, variant: variant)
                    let file = try handle(fileID: use.fileID, lease: use.lease, mediaID: media.mediaID, message: message,
                        target: target, generation: generation, family: family, identity: identity, previewSize: size)
                    await use.lease.release(); finishIdentity(family)
                    return file
                } catch { await use.lease.release(); throw error }
            } catch let admission as AdmissionReady {
                finishIdentity(family); releaseCapacity(ticket); ticket = admission.ticket
            } catch { finishIdentity(family); throw error }
        }
    }

    private func rememberAuthorization(_ grant: Grant, fileURL: URL, key: ReadKey) {
        authorizations[key] = .init(grant: grant, fileURL: fileURL)
        authorizationRecency.removeAll { $0 == key }; authorizationRecency.append(key)
        while authorizationRecency.count > 64 {
            authorizations.removeValue(forKey: authorizationRecency.removeFirst())
        }
    }

    private func bind(identity: String, family: String, mediaID: MediaID, fileID: LocalResourceFileID, variant: ResourceVariantDescriptor?) async throws {
        guard identities[family] == identity else { throw ResourceStorageError.unavailable }
        let previous = try await files.bindDownload(identity: identity, family: family, mediaID: mediaID, fileID: fileID, variant: variant)
        grants = grants.filter { $0.value.family != family || $0.value.identity == identity }
        authorizations = authorizations.filter { $0.value.grant.family != family || $0.value.grant.identity == identity }
        authorizationRecency.removeAll { authorizations[$0] == nil }
        for file in previous where try !journal.hasCacheBindings(fileID: file) { try await files.retireCachedFile(file) }
        try requireOpen()
        guard identities[family] == identity else { throw ResourceStorageError.unavailable }
    }

    private func handle(fileID: LocalResourceFileID, lease: ResourceFileLease, mediaID: MediaID, message: MediaMessageLocation?,
                        target: ClientMediaTransferTarget, generation: Data, family: String, identity: String, previewSize: MediaImagePreviewSize? = nil) throws -> ResourceCachedFile {
        guard grants.count < 256 else { throw ResourceStorageError.capacityExceeded }
        let url = lease.fileURL
        try requireOpen()
        try journal.requireMessageAccess(message, mediaID: mediaID)
        guard target.expiresAt > Date() else { throw ResourceStorageError.unavailable }
        guard generation == (try journal.currentAccessGeneration()), identities[family] == identity else { throw ResourceStorageError.unavailable }
        let id = UUID()
        let grant = Grant(mediaID: mediaID, fileID: fileID, checksum: target.checksum, bytes: target.expectedByteCount,
            message: message, authority: .message(target.expiresAt), previewSize: previewSize,
            generation: generation, family: family, identity: identity)
        grants[id] = grant
        if let message {
            rememberAuthorization(grant, fileURL: url, key: .init(message: message, mediaID: mediaID, size: previewSize))
        }
        return .init(id: id, mediaID: mediaID, fileURL: url, owner: self)
    }

    private func fetch(identity: String, mediaID: MediaID, message: MediaMessageLocation?, target: ClientMediaTransferTarget, purpose: DownloadPurpose = .original, allowBackground: Bool = true, restoringNativeJobID: UUID? = nil, ticket: UUID? = nil) async throws -> DownloadUse {
        try requireOpen()
        let key = target.checksum.value + ":" + String(target.expectedByteCount)
        let transient = purpose.transient
        // A native recovery must join its current physical publisher before
        // retiring that publisher's raw inbox. Ordinary cache readers do not
        // dispose native source ownership and can still use ready bytes.
        let joinsNativePublisher = restoringNativeJobID != nil && flights[key]?.finished == false
        if !joinsNativePublisher, let existing = try journal.cacheFile(identity: identity),
           let lease = try? await files.borrowVerified(id: existing, checksum: target.checksum, bytes: target.expectedByteCount) {
            do {
                if !transient {
                    try journal.completeCachedForegroundDownloads(identity: key, fileID: existing,
                        idleOwner: flights[key]?.finished != false ? foregroundOwner : nil)
                }
                return .init(fileID: existing, lease: lease)
            } catch { await lease.release(); throw error }
        }
        try requireOpen()
        if !joinsNativePublisher, let matching = try journal.matchingFile(checksum: target.checksum, byteCount: target.expectedByteCount),
           let lease = try? await files.borrowVerified(id: matching.id, checksum: target.checksum, bytes: target.expectedByteCount) {
            do {
                if !transient {
                    try journal.completeCachedForegroundDownloads(identity: key, fileID: matching.id,
                        idleOwner: flights[key]?.finished != false ? foregroundOwner : nil)
                }
                return .init(fileID: matching.id, lease: lease)
            } catch { await lease.release(); throw error }
        }
        try requireOpen()
        // Failed/cancelled results may still have older consumers unwinding.
        // Do not join that obsolete result or replace its per-key user count.
        if flights[key]?.finished == true || flights[key]?.cancelling == true {
            try await waitForFinishedFlight(key)
            throw AdmissionReady(ticket: nil)
        }
        if let ticket, capacityReservations[ticket] != key { releaseCapacity(ticket) }
        let ownsCapacity = ticket.map { capacityReservations[$0] == key } ?? false
        if flights[key] == nil, !ownsCapacity,
           flights.count + capacityReservations.count >= 4 || !capacityOrder.isEmpty || capacityReservations.values.contains(key) {
            let reserved = try await waitForPhysicalCapacity(key)
            // Authorization and account facts may change while waiting. The
            // caller rebuilds them while retaining this one reserved slot.
            throw AdmissionReady(ticket: reserved)
        }
        let flight: SharedOperation<LocalResourceFileID>
        if let existing = flights[key] {
            let priority = NetworkWorkScope.context?.priority ?? .interactive
            if !transient, let job = existing.jobID {
                try journal.promoteForegroundDownload(job, owner: foregroundOwner, priority: priority)
            }
            existing.demand.promote(to: priority)
            flight = existing.operation
        }
        else {
            guard flights.count < 4 else { throw ResourceStorageError.capacityExceeded }
            let demand = ByteTransferDemand(priority: NetworkWorkScope.context?.priority ?? .interactive)
            flight = SharedOperation {
                try await ByteTransferWorkScope.$demand.withValue(demand) {
                    try await self.transfer(key: key, mediaID: mediaID, message: message, target: target, purpose: purpose, allowBackground: allowBackground, restoringNativeJobID: restoringNativeJobID)
                }
            }
            flights[key] = .init(operation: flight, demand: demand, transient: transient)
            releaseCapacity(ticket)
            wakeCapacityWaiters()
        }
        flights[key]?.users += 1
        do {
            let id = try await flight.value
            try requireOpen()
            let lease = try await files.borrowVerified(id: id, checksum: target.checksum, bytes: target.expectedByteCount)
            if !transient, flights[key]?.transient == true {
                do { try journal.completeCachedForegroundDownloads(identity: key, fileID: id, idleOwner: foregroundOwner) }
                catch { await lease.release(); throw error }
            }
            let requiresFreshAuthorization = flights[key]?.requiresFreshAuthorization ?? false
            await finishFlightUser(key)
            return .init(fileID: id, lease: lease, requiresFreshAuthorization: requiresFreshAuthorization)
        } catch { await finishFlightUser(key); throw error }
    }

    private func transfer(key: String, mediaID: MediaID, message: MediaMessageLocation?, target: ClientMediaTransferTarget, purpose: DownloadPurpose, allowBackground: Bool, restoringNativeJobID: UUID?) async throws -> LocalResourceFileID {
        let transient = purpose.transient
        var foreground: ResourceTransferStaging?
        var discardInterruptedTransfer = transient
        var backgroundFile: BackgroundDownloadedFile?
        var foregroundJob: UUID?
        do {
            try requireOpen()
            // Another owner may have published identical verified bytes after
            // admission but before this account flight actually began.
            if let matching = try journal.matchingFile(checksum: target.checksum, byteCount: target.expectedByteCount),
               let lease = try? await files.borrowVerified(id: matching.id, checksum: target.checksum, bytes: target.expectedByteCount) {
                flights[key]?.publication = lease
                if !transient { try journal.completeCachedForegroundDownloads(identity: key, fileID: matching.id) }
                await finishFlightTransfer(key)
                return matching.id
            }
            if case .rendition = purpose, let local = try await files.reuseUploadedRendition(mediaID: mediaID, target: target) {
                flights[key]?.publication = local.lease
                await finishFlightTransfer(key)
                return local.id
            }
            let reservation: ResourceTransferStaging
            let nativeRange = transient ? nil : try journal.activeBackgroundRange(identity: key)
            if transient {
                // No message job is created for a rendition or a favorite.
                // A manifest-backed favorite can still reuse verified blocks.
                if case .favorite(let id) = purpose, target.blockManifest != nil {
                    reservation = try await files.reserveSharedMedia(identity: key, bytes: target.expectedByteCount)
                    foreground = reservation
                    discardInterruptedTransfer = false
                    try journal.requireFavoriteAccess(id, mediaID: mediaID, bytes: target.expectedByteCount)
                    try await network.rangeTransfer?.recoverStaging(target: target, destination: reservation.fileURL)
                } else {
                    reservation = try await files.reserveTransient(identity: "rendition:" + key, bytes: target.expectedByteCount)
                    foreground = reservation
                }
                try requireOpen()
                do { try await network.download(target: target, to: reservation.fileURL) }
                catch ClientMediaTransferError.targetExpired {
                    guard case .favorite(let id) = purpose, let manifest = target.blockManifest else {
                        throw ClientMediaTransferError.targetExpired
                    }
                    try journal.requireFavoriteAccess(id, mediaID: mediaID, bytes: target.expectedByteCount)
                    let fresh = try await network.authorizedFavoriteTarget(mediaID: mediaID, favoriteID: id)
                    guard fresh.blockManifest == manifest else { throw RangeDownloadError.versionChanged }
                    try journal.requireFavoriteAccess(id, mediaID: mediaID, bytes: target.expectedByteCount)
                    try await network.download(target: fresh.restrictingNetwork(to: target.networkConstraints), to: reservation.fileURL)
                }
            } else if allowBackground, let background, target.backgroundDownloadAuthorization != nil,
                      nativeRange == nil, restoringNativeJobID != nil || target.blockManifest == nil {
                flights[key]?.requiresFreshAuthorization = true
                let result = try await background.download(mediaID: mediaID, message: message, initialTarget: target, restoringJobID: restoringNativeJobID)
                backgroundFile = result; reservation = result.reservation
            } else {
                let job = try nativeRange?.id ?? journal.beginForegroundDownload(identity: key, mediaID: mediaID, message: message,
                    bytes: target.expectedByteCount, checksum: target.checksum, owner: foregroundOwner,
                    priority: flights[key]?.demand.priority ?? NetworkWorkScope.context?.priority ?? .interactive)
                foregroundJob = job
                flights[key]?.jobID = job
                if target.blockManifest != nil {
                    reservation = try await files.reserveSharedMedia(identity: key, bytes: target.expectedByteCount)
                } else {
                    reservation = try await files.reserveTransient(identity: key, bytes: target.expectedByteCount)
                }
                foreground = reservation
                try requireOpen()
                try await network.rangeTransfer?.recoverStaging(target: target, destination: reservation.fileURL)
                if let background, let message, let writer = network.rangeTransfer,
                   target.blockManifest != nil, target.backgroundDownloadAuthorization != nil,
                   target.url.scheme?.lowercased() == "https",
                   nativeRange != nil || flights[key]?.demand.priority != .background {
                    let delegated = try await receiveMissingRanges(job: job, mediaID: mediaID, message: message,
                        target: target, reservation: reservation, background: background, writer: writer,
                        restoring: nativeRange?.request)
                    if delegated { flights[key]?.requiresFreshAuthorization = true }
                } else if nativeRange != nil {
                    throw ResourceStorageError.unavailable
                }
                try await ResourceDownloadProgressScope.$context.withValue(.init(job: job, hub: progress)) {
                    try await ResourceTransferWaitScope.$context.withValue(.init(transfer: .download(job), hub: progress)) {
                        do { try await self.network.download(target: target, to: reservation.fileURL) }
                        catch ClientMediaTransferError.targetExpired where target.blockManifest != nil {
                            let fresh = try await self.network.authorizedTarget(mediaID: mediaID, message: message)
                            guard target.blockManifest == fresh.blockManifest else { throw RangeDownloadError.versionChanged }
                            try await self.network.download(target: fresh.restrictingNetwork(to: target.networkConstraints), to: reservation.fileURL)
                        }
                    }
                }
                try requireOpen()
                if let foregroundJob { try journal.foregroundDownloadAwaitingVerification(foregroundJob, owner: foregroundOwner) }
            }
            try requireOpen()
            let publication = try await files.publishDownload(of: reservation.fileURL, reservation: reservation,
                byteCount: target.expectedByteCount, checksum: target.checksum)
            flights[key]?.publication = publication.lease
            if let foregroundJob { try journal.completeForegroundDownload(foregroundJob, owner: foregroundOwner, fileID: publication.id) }
            try requireOpen()
            if let backgroundFile { try await background?.didPublish(backgroundFile) }
            if let foreground { try await files.releaseTransient(foreground.id, discard: true) }
            await finishFlightTransfer(key)
            return publication.id
        } catch {
            // Return the physical writer's claim before exposing an idle job
            // that management commands can cancel or resume.
            if let foreground { try? await files.releaseTransient(foreground.id, discard: discardInterruptedTransfer) }
            if let backgroundFile { try? await background?.didNotPublish(backgroundFile) }
            if let foregroundJob {
                try? journal.detachRangeOwner(foregroundJob, owner: foregroundOwner)
                if let control = try? journal.pauseForegroundDownload(foregroundJob, owner: foregroundOwner, issue: Self.downloadIssue(error)), control == .cancel {
                    try? await files.cancelForegroundDownload(foregroundJob)
                }
            }
            // Durable foreground checkpoints can resume under a fresh plan.
            // Background bytes retain their single owner until publication or drain.
            await finishFlightTransfer(key)
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    /// A range is delegated only after the OS received an explicit capability.
    /// The same logical job alternates between the two writer owners. A crash
    /// can replay a verified inbox, never append a fragment to another version.
    private func receiveMissingRanges(job: UUID, mediaID: MediaID, message: MediaMessageLocation,
                                      target: ClientMediaTransferTarget, reservation: ResourceTransferStaging,
                                      background: BackgroundDownloadCoordinator, writer: URLSessionMediaByteTransfer,
                                      restoring: BackgroundRangeRequest?) async throws -> Bool {
        guard let manifest = target.blockManifest else { throw ClientMediaTransferError.invalidTarget }
        var restoring = restoring
        var received = false
        var current = target
        while true {
            try requireOpen()
            try journal.requireMessageAccess(message, mediaID: mediaID)
            let initial: ClientMediaTransferTarget
            let request: BackgroundRangeRequest
            if let saved = restoring {
                guard saved.matches(manifest) else { throw RangeDownloadError.versionChanged }
                // The native mapping may already be downloaded. It needs
                // the current object authority, not a second range request.
                request = saved
                initial = current
                restoring = nil
            } else {
                // Playback readers use the same foreground block coordinator.
                // Delegate only while this writer owns the staging file alone.
                guard await files.hasExclusiveSharedMediaClaim(reservation.id),
                      let gap = try await writer.missingRanges(target: current, destination: reservation.fileURL).first else { break }
                let interval = try ResourceByteRange(lowerBound: gap.lowerBound, upperBound: gap.upperBound - 1)
                do {
                    initial = try await network.authorizedRangeTarget(mediaID: mediaID, message: message,
                        range: interval, generation: UUID(), manifest: manifest).restrictingNetwork(to: target.networkConstraints)
                } catch BackgroundTransferError.unsupported {
                    break
                } catch ClientMediaTransferError.invalidTarget {
                    // A provider without delegated intervals uses authenticated
                    // foreground blocks. It must never restart an entire GET.
                    break
                } catch ClientMediaTransferError.serverStatus(let code) where [400,404,405,501].contains(code) {
                    break
                }
                guard let grant = initial.backgroundDownloadAuthorization,
                      let grantRange = BackgroundRangeRequest(grant), grantRange.matches(manifest),
                      grantRange.interval == interval else { throw BackgroundTransferError.invalidAuthorization }
                request = grantRange
                try requireOpen()
                try journal.requireMessageAccess(message, mediaID: mediaID)
                guard await files.hasExclusiveSharedMediaClaim(reservation.id) else { break }
                do { try await background.handOffRange(jobID: job, owner: foregroundOwner, target: initial) }
                catch BackgroundTransferError.capacityExceeded { break }
            }
            let receipt = try await background.download(mediaID: mediaID, message: message, initialTarget: initial, restoringJobID: job)
            guard receipt.range == request else { throw BackgroundTransferError.mappingConflict }
            do {
                try requireOpen()
                try journal.requireMessageAccess(message, mediaID: mediaID)
                let generation = try journal.currentAccessGeneration()
                let fresh = try await network.authorizedTarget(mediaID: mediaID, message: message)
                guard fresh.blockManifest == manifest else { throw RangeDownloadError.versionChanged }
                try requirePlaybackAccess(mediaID: mediaID, message: message, generation: generation, expiresAt: fresh.expiresAt)
                current = fresh.restrictingNetwork(to: target.networkConstraints)
                try await writer.commitBackground(target: current, range: request.interval, destination: reservation.fileURL,
                    inbox: receipt.fileURL)
                try requirePlaybackAccess(mediaID: mediaID, message: message, generation: generation, expiresAt: current.expiresAt)
            } catch {
                // A refused or mismatched receipt must not be retried forever
                // as a downloaded job. A transport outage leaves it recoverable.
                let issue = Self.downloadIssue(error)
                if issue == .integrity || issue == .unavailable {
                    try await background.rejectRange(receipt, issue: issue)
                }
                throw error
            }
            try await background.didCommitRange(receipt, owner: foregroundOwner)
            received = true
        }
        return received
    }

    private func finishFlightUser(_ key: String) async {
        guard var flight = flights[key] else { return }
        flight.users -= 1
        if flight.transient, flight.users == 0, !flight.finished {
            flight.cancelling = true
            flight.operation.cancel()
        }
        flights[key] = flight
        await releaseFinishedFlight(key)
    }

    private func finishFlightTransfer(_ key: String) async {
        flights[key]?.finished = true
        await releaseFinishedFlight(key)
    }

    private func releaseFinishedFlight(_ key: String) async {
        guard let flight = flights[key], flight.finished, flight.users == 0 else { return }
        flights.removeValue(forKey: key)
        wakeCapacityWaiters()
        recoveryWake?.yield(())
        let waiters = finishedFlightWaiters.removeValue(forKey: key) ?? [:]
        for waiter in waiters.values { waiter.yield(()); waiter.finish() }
        await flight.publication?.release()
    }

    private func waitForFinishedFlight(_ key: String) async throws {
        let observation = ResourceTransferWaitScope.context?.begin(.transferSlot)
        defer { observation?.end() }
        guard flights[key]?.finished == true || flights[key]?.cancelling == true else { return }
        let id = UUID(), signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        finishedFlightWaiters[key, default: [:]][id] = signal.continuation
        defer {
            finishedFlightWaiters[key]?.removeValue(forKey: id)
            if finishedFlightWaiters[key]?.isEmpty == true { finishedFlightWaiters.removeValue(forKey: key) }
            signal.continuation.finish()
        }
        var iterator = signal.stream.makeAsyncIterator()
        while flights[key]?.finished == true || flights[key]?.cancelling == true {
            try requireOpen()
            guard await iterator.next() != nil else { throw CancellationError() }
        }
        try requireOpen()
    }

    private func waitForPhysicalCapacity(_ key: String) async throws -> UUID? {
        let observation = ResourceTransferWaitScope.context?.begin(.transferSlot)
        defer { observation?.end() }
        // At most 16 page callers plus two independently admitted recovery
        // workers share four physical slots; queue storage is bounded as well.
        guard capacityWaiters.count < 14 else { throw ResourceOperationScopeError.busy }
        let id = UUID(), signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        capacityWaiters[id] = .init(key: key, priority: NetworkWorkScope.context?.priority ?? .interactive,
            enqueuedAt: ProcessInfo.processInfo.systemUptime, continuation: signal.continuation)
        capacityOrder.append(id)
        defer {
            capacityWaiters.removeValue(forKey: id); capacityOrder.removeAll { $0 == id }
            signal.continuation.finish(); wakeCapacityWaiters()
        }
        var iterator = signal.stream.makeAsyncIterator()
        while true {
            try requireOpen()
            if flights[key]?.finished == false && flights[key]?.cancelling == false { return nil }
            if nextCapacityWaiter() == id, flights[key] == nil,
               !capacityReservations.values.contains(key), flights.count + capacityReservations.count < 4 {
                capacityReservations[id] = key
                return id
            }
            guard await iterator.next() != nil else { throw CancellationError() }
        }
    }

    private func releaseCapacity(_ ticket: UUID?) {
        if let ticket, capacityReservations.removeValue(forKey: ticket) != nil { wakeCapacityWaiters() }
    }
    private func wakeCapacityWaiters() {
        for waiter in capacityWaiters.values { waiter.continuation.yield(()) }
    }

    private func nextCapacityWaiter() -> UUID? {
        let now = ProcessInfo.processInfo.systemUptime
        var selected: UUID?, best = Int.max
        for id in capacityOrder {
            guard let waiter = capacityWaiters[id], flights[waiter.key] == nil,
                  !capacityReservations.values.contains(waiter.key) else { continue }
            let effective = max(0, waiter.priority.rawValue - Int(max(0, now - waiter.enqueuedAt) / 15))
            // Strict comparison preserves FIFO within each effective priority.
            if effective < best { best = effective; selected = id }
        }
        return selected
    }

    var admissionCounts: (waiting: Int, reserved: Int, flights: Int) { (capacityWaiters.count, capacityReservations.count, flights.count) }

    fileprivate func borrow(_ id: UUID) async throws -> ResourceFileLease {
        try requireOpen()
        guard var grant = grants[id], identities[grant.family] == grant.identity else { throw ResourceStorageError.unavailable }
        try grant.requireLocalAccess(journal)
        if case .avatar(let authorization) = grant.authority {
            try await authorization.requireValid()
            guard grant.generation == (try journal.currentAccessGeneration()) else { throw ResourceStorageError.unavailable }
        } else if grant.generation != (try journal.currentAccessGeneration()) || grant.expired {
            let generation = try journal.currentAccessGeneration()
            if let key = grant.key {
                // Never substitute a different file under a previously issued
                // handle, even if the replacement has the same media ID.
                guard let current = try localGrant(key, generation: generation),
                      current.fileID == grant.fileID, current.identity == grant.identity
                else { throw ResourceStorageError.unavailable }
                grant = current
            } else {
                // Without a business source there is no local revocation check.
                let target = try await network.authorizedTarget(mediaID: grant.mediaID, message: nil)
                try requireOpen()
                guard grants[id] != nil, identities[grant.family] == grant.identity,
                      generation == (try journal.currentAccessGeneration()), target.checksum == grant.checksum,
                      target.expectedByteCount == grant.bytes, target.preview == nil, target.expiresAt > Date()
                else { throw ResourceStorageError.unavailable }
                grant = .init(mediaID: grant.mediaID, fileID: grant.fileID, checksum: grant.checksum, bytes: grant.bytes,
                    message: nil, authority: .message(target.expiresAt), generation: generation, family: grant.family, identity: grant.identity)
            }
            grants[id] = grant
        }
        let lease = try await files.borrow(grant.fileID)
        do {
            try requireOpen()
            guard grants[id] != nil, identities[grant.family] == grant.identity, grant.generation == (try journal.currentAccessGeneration()) else { throw ResourceStorageError.unavailable }
            if case .avatar(let authorization) = grant.authority { try await authorization.requireValid() }
            try requireOpen()
            guard grants[id] != nil, identities[grant.family] == grant.identity,
                  grant.generation == (try journal.currentAccessGeneration()) else { throw ResourceStorageError.unavailable }
            try grant.requireLocalAccess(journal)
            if grant.expired { throw ResourceStorageError.unavailable }
            if let key = grant.key { rememberAuthorization(grant, fileURL: lease.fileURL, key: key) }
            return lease
        } catch { await lease.release(); throw error }
    }

    fileprivate func releaseHandle(_ id: UUID) {
        if let grant = grants.removeValue(forKey: id) { pruneIdentity(grant.family) }
    }

    private func finishIdentity(_ family: String) {
        let remaining = identityUsers[family, default: 1] - 1
        identityUsers[family] = remaining == 0 ? nil : remaining
        pruneIdentity(family)
    }

    private func pruneIdentity(_ family: String) {
        guard identityUsers[family] == nil, !grants.values.contains(where: { $0.family == family }) else { return }
        identities.removeValue(forKey: family); avatarVersions.removeValue(forKey: family)
    }

    private func finishMedia(_ mediaID: MediaID) {
        let remaining = mediaUsers[mediaID, default: 1] - 1
        mediaUsers[mediaID] = remaining == 0 ? nil : remaining
        if remaining == 0 { revisions.removeValue(forKey: mediaID) }
    }

    /// The projection has already revoked this message. Invalidate only its
    /// readers. Another message or saved favorite can still own the same file.
    public func invalidateMessage(_ message: MediaMessageLocation, mediaID: MediaID) {
        for (id, playback) in playbackCancellations where playback.mediaID == mediaID && playback.message == message {
            playbackCancellations[id] = nil
            playback.cancel()
        }
        authorizations = authorizations.filter { $0.key.mediaID != mediaID || $0.value.grant.message != message }
        authorizationRecency.removeAll { authorizations[$0] == nil }
        let removed = grants.filter { $0.value.mediaID == mediaID && $0.value.message == message }
        for id in removed.keys { releaseHandle(id) }
    }

    public func discard(_ mediaID: MediaID) async throws {
        try requireOpen()
        if mediaUsers[mediaID] != nil { revisions[mediaID] = UUID() }
        for (id, playback) in playbackCancellations where playback.mediaID == mediaID {
            playbackCancellations[id] = nil
            playback.cancel()
        }
        authorizations = authorizations.filter { $0.key.mediaID != mediaID }
        authorizationRecency.removeAll { $0.mediaID == mediaID }
        let removedFamilies = Set(grants.values.filter { $0.mediaID == mediaID }.map(\.family))
        grants = grants.filter { $0.value.mediaID != mediaID }
        for family in removedFamilies { pruneIdentity(family) }
        let candidates = try journal.cachedFiles(mediaID: mediaID)
        try journal.removeCacheBindings(mediaID: mediaID)
        for file in candidates where try !journal.hasCacheBindings(fileID: file) { try await files.retireCachedFile(file) }
    }

    /// Management controls the physical task. Cancelling one download() waiter
    /// remains independent and does not invoke this account-level command.
    func controlForegroundDownload(_ id: UUID, control: ResourceDownloadControl) async throws {
        try requireOpen()
        let flight = flights.values.first { $0.jobID == id && !$0.finished }?.operation
        let resumption = resumedDownloads[id]
        let idle = try journal.requestForegroundDownloadControl(id, control: control,
            liveOwner: flight != nil || resumption != nil ? foregroundOwner : nil)
        // No suspension between recording intent and signalling actual owners.
        flight?.cancel(); resumption?.cancel()
        if idle && control == .cancel { try await files.cancelForegroundDownload(id) }
    }
    func cancelBackgroundResumption(_ id: UUID) { resumedDownloads[id]?.cancel() }

    public func close() async {
        closed = true; grants.removeAll(); identities.removeAll(); avatarVersions.removeAll()
        authorizations.removeAll(); authorizationRecency.removeAll()
        for playback in playbackCancellations.values { playback.cancel() }
        playbackCancellations.removeAll()
        recoveryWake?.finish()
        for waiter in capacityWaiters.values { waiter.continuation.finish() }
        capacityWaiters.removeAll(); capacityOrder.removeAll(); capacityReservations.removeAll()
        for group in finishedFlightWaiters.values { for waiter in group.values { waiter.finish() } }
        finishedFlightWaiters.removeAll()
        let resumptions = Array(resumedDownloads.values)
        for work in resumptions { work.cancel() }
        let active = flights.values.map(\.operation)
        for flight in active { flight.cancel() }
        await background?.close()
        await recoveryActivity.close()
        await operations.close()
        await recoveryOperations.close()
        for work in resumptions { _ = await work.result }
        for flight in active { _ = await flight.result }
    }

    /// Account activity, separate from any page. Cancellation only detaches
    /// the scheduler waiter; close() cancels and drains its actual owned work.
    public func runRecovery() async throws {
        try requireOpen()
        guard !recoveryRunning else { throw ResourceOperationScopeError.busy }
        recoveryRunning = true; recoveryFailure = nil
        let generation = UUID(); recoveryGeneration = generation
        automaticConditions = automaticNetwork.initial
        let updates = automaticNetwork.updates()
        let networkObserver = Task {
            for await conditions in updates {
                guard !Task.isCancelled else { return }
                self.updateAutomaticNetwork(conditions, generation: generation)
            }
        }
        let wakes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        recoveryWake = wakes.continuation
        defer { recoveryRunning = false; recoveryGeneration = nil; networkObserver.cancel(); recoveryWake = nil; wakes.continuation.finish(); progress.setNetworkWaits([:]) }
        try journal.recoverIdleDownloadClaims(owner: foregroundOwner, liveJobs: Set(resumedDownloads.keys),
            liveIdentities: Set(flights.filter { !$0.value.finished }.map(\.key)))
        let schedule = CommandRetrySchedule(nextAttemptAt: { try await self.nextRecoveryAttempt() }, updates: journal.downloadResumeSchedule().updates)
            .waking(on: wakes.stream)
        try await recoveryActivity.run {
            try await CommandRetryScheduler(schedule: schedule, flush: {
                try await self.resumeRequestedDownloads()
            }, now: self.recoveryNow).run()
        }
    }

    private func resumeRequestedDownloads() async throws {
        try requireOpen()
        if let recoveryFailure { throw recoveryFailure }
        for id in try journal.requestedDownloads(excluding: Set(resumedDownloads.keys), now: recoveryNow(), allowingAutomatic: automaticConditions.permitsAutomaticDownload) {
            guard resumedDownloads.count < 2 else { break }
            let work = SharedOperation { try await self.performOwnedResume(id) }
            resumedDownloads[id] = work
        }
    }

    private func nextRecoveryAttempt() throws -> Date? {
        try requireOpen()
        if let recoveryFailure { throw recoveryFailure }
        if resumedDownloads.count < 2 {
            if automaticConditions.permitsAutomaticDownload { try journal.requeueRecoverableAutomaticDownloads() }
            try journal.enqueueAutomaticDownloads()
        }
        let waiting = try journal.automaticNetworkWaitingJobs()
        let reason: ResourceTransferWaitingReason? = automaticConditions.permitsAutomaticDownload ? nil : (automaticConditions.available ? .networkPolicy : .network)
        progress.setNetworkWaits(reason.map { value in Dictionary(uniqueKeysWithValues: waiting.map { (.download($0), value) }) } ?? [:])
        guard resumedDownloads.count < 2 else { return nil }
        return try journal.nextRequestedDownloadAttempt(excluding: Set(resumedDownloads.keys), allowingAutomatic: automaticConditions.permitsAutomaticDownload)
    }

    var automaticNetworkConditions: ResourceAutomaticNetworkConditions { automaticConditions }

    private func updateAutomaticNetwork(_ value: ResourceAutomaticNetworkConditions, generation: UUID) {
        guard !closed, recoveryGeneration == generation, automaticConditions != value else { return }
        automaticConditions = value
        recoveryWake?.yield(())
    }

    private func performOwnedResume(_ id: UUID) async throws {
        defer { resumedDownloads.removeValue(forKey: id); recoveryWake?.yield(()) }
        do { try await performResume(id) }
        catch {
            if !(error is CancellationError), !closed, recoveryRunning { recoveryFailure = error }
            throw error
        }
    }

    private func performResume(_ id: UUID) async throws {
        try requireOpen()
        guard let request = try journal.claimDownloadResume(id, owner: foregroundOwner, now: recoveryNow()) else { return }
        do {
            _ = try await recoveryOperations.run {
                try await ResourceTransferWaitScope.$context.withValue(.init(transfer: .download(request.id), hub: self.progress)) {
                    try await NetworkWorkScope.$context.withValue(.init(service: "resources", priority: request.priority, isRetry: true)) {
                        try await self.performDownload(.init(mediaID: request.mediaID), message: request.message, resuming: request)
                    }
                }
            }
        } catch {
            // A shared byte writer may outlive this waiter's cancellation.
            // Never expose its own checkpoint as idle before it actually drains.
            if let identity = try journal.currentDownloadIdentity(request.id), let flight = flights[identity], flight.jobID == request.id, !flight.finished { _ = await flight.operation.result }
            // Ordinary transfer failures have now become durable task facts.
            // A journal failure must reach the account activity's diagnostics;
            // swallowing it would strand a claimed job until the next launch.
            if request.transport == .background {
                try journal.releaseBackgroundResume(id, owner: foregroundOwner, issue: Self.downloadIssue(error))
            } else if try journal.pauseForegroundDownload(id, owner: foregroundOwner, issue: Self.downloadIssue(error)) == .cancel {
                try await files.cancelForegroundDownload(id)
            }
            if request.priority == .background, !closed, !Task.isCancelled,
               error is ResourceAutomaticDownloadError || Self.retryableAutomaticFailure(error) {
                try journal.recordAutomaticDownloadFailure(request.id, issue: Self.downloadIssue(error), now: recoveryNow(),
                    retryAfter: (error as? HTTPFailure)?.retryAfter)
            }
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
        }
    }

    private static func retryableAutomaticFailure(_ error: any Error) -> Bool {
        if case ClientMediaTransferError.serverStatus(let status) = error { return [408,429].contains(status) || status >= 500 }
        if error as? ClientMediaTransferError == .targetExpired { return true }
        if let error = error as? URLError {
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
                    .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed].contains(error.code)
        }
        if let error = error as? HTTPFailure {
            return error.kind == .transport || error.kind == .deadlineExceeded || [408,429].contains(error.statusCode ?? 0) || (error.statusCode ?? 0) >= 500
        }
        return false
    }

    private static func downloadIssue(_ error: any Error) -> ResourceDownloadIssue {
        switch error {
        case ResourceAutomaticDownloadError.policyRestricted: .policy
        case is CancellationError, ResourceStorageError.closed: .interrupted
        case ResourceStorageError.integrityMismatch, ClientMediaTransferError.byteCountMismatch,
             ClientMediaTransferError.checksumMismatch, RangeDownloadError.versionChanged: .integrity
        case ResourceStorageError.capacityExceeded: .space
        case ClientMediaTransferError.authorizationDenied, ClientMediaTransferError.authorizationUnavailable, ResourceStorageError.unavailable: .unavailable
        case ClientMediaTransferError.serverStatus(401), ClientMediaTransferError.serverStatus(403): .unavailable
        case let error as HTTPFailure where [401,403].contains(error.statusCode ?? 0): .unavailable
        case let error as CocoaError where error.code == .fileWriteOutOfSpace: .space
        case let error as POSIXError where error.code == .ENOSPC: .space
        default: .network
        }
    }

    func restrictNetwork(_ target: ClientMediaTransferTarget, automatic: Bool) throws -> ClientMediaTransferTarget {
        try target.restrictingNetwork(to: journal.downloadNetworkPreferences().constraints(automatic: automatic))
    }

    /// Never start a second writer for a block already owned by the OS.
    /// Readers of other intervals can still seek immediately.
    func waitForBackgroundRange(target: ClientMediaTransferTarget, range: Range<Int64>) async throws {
        let key = target.checksum.value + ":" + String(target.expectedByteCount)
        if let entry = try journal.activeBackgroundRange(identity: key) {
            try requireOpen()
            let interval = entry.request.interval
            guard interval.lowerBound < range.upperBound && interval.upperBound >= range.lowerBound else { return }
            guard let manifest = target.blockManifest, entry.request.matches(manifest) else { throw RangeDownloadError.versionChanged }
            try await journal.waitUntilRangeReleased(identity: key, generation: entry.request.generation)
        }
    }

    func registerPlayback(id: UUID, mediaID: MediaID, message: MediaMessageLocation, cancel: @escaping @Sendable () -> Void) throws {
        try requireOpen()
        guard playbackCancellations[id] == nil else { throw ResourceStorageError.conflict }
        guard playbackCancellations.count < 16 else { throw ResourceStorageError.capacityExceeded }
        playbackCancellations[id] = (mediaID, message, cancel)
    }

    func unregisterPlayback(id: UUID) { playbackCancellations[id] = nil }

    func requirePlaybackAccess(mediaID: MediaID, message: MediaMessageLocation, generation: Data, expiresAt: Date) throws {
        try requireOpen()
        try journal.requireMessageAccess(message, mediaID: mediaID)
        guard generation == (try journal.currentAccessGeneration()), expiresAt > Date() else {
            throw ResourceStorageError.unavailable
        }
    }

    func requireOpen() throws {
        try Task.checkCancellation()
        guard !closed else { throw ResourceStorageError.closed }
    }


}
