import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMApp

struct ResourceMediaTestCachePolicy: Sendable {
    let maximumByteCount: Int64
    let maximumEntryCount: Int
    let maximumAge: TimeInterval
    init(maximumByteCount: Int64 = 512 * 1_024 * 1_024, maximumEntryCount: Int = 256,
         maximumAge: TimeInterval = 7 * 24 * 60 * 60) {
        precondition(maximumByteCount > 0 && maximumEntryCount > 0 && maximumAge.isFinite && maximumAge > 0)
        self.maximumByteCount = maximumByteCount; self.maximumEntryCount = maximumEntryCount; self.maximumAge = maximumAge
    }
}

/// Every file-lifetime test uses the account journal and the real byte owner.
/// There is no second downloader-specific file layout in test fixtures.
@MainActor
func makeResourceMediaTestDownloader(
    downloader: ClientMediaDownloadService, directory: URL,
    cachePolicy: ResourceMediaTestCachePolicy = .init()
) async throws -> ResourceMediaTestOwner {
    let user = try UserID("resource-media-test-account")
    let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "IM.sqlite"),
        installationBinding: .init(value: UUID(uuidString: "B6B2F8F9-EBD7-471D-B997-E38239B99F00")!), userID: user)
    let scope = AccountStorageScope(incarnation: UUID(), accountID: user, directory: directory, cacheDirectory: directory.appending(path: "cache-scope"))
    let center = try await ResourceCenter.make(scope: scope, store: store, policy: .testBounded(cachePolicy.maximumByteCount))
    return .init(downloader: .init(cache: try await center.downloadCache(using: downloader), center: center), store: store,
                 center: center, cachePolicy: cachePolicy)
}

/// The production center shares the account database and must not close it.
/// This standalone test owner supplies that account teardown after I/O drains.
struct ResourceMediaTestOwner: ConversationMediaDownloading, ConversationMediaCacheDiscarding {
    func cachedFile(_ media: MediaReference, message: MediaMessageLocation?) async throws -> DownloadedConversationMedia? { try await downloader.cachedFile(media, message: message) }
    func borrowCached(_ media: MediaReference, message: MediaMessageLocation?) async throws -> ConversationMediaFileLease? { try await downloader.borrowCached(media, message: message) }
    let downloader: ForegroundConversationMediaDownloader
    let store: GRDBLocalSyncStore
    let center: ResourceCenter
    let cachePolicy: ResourceMediaTestCachePolicy
    func download(_ media: MediaReference, message: MediaMessageLocation? = nil) async throws -> DownloadedConversationMedia {
        try await downloader.download(media, message: message)
    }
    func avatar(_ access: ResourceAvatarAccess, home: ResourceHome) async throws -> ConversationMediaFileLease {
        let remaining = access.plan?.expiresAt.timeIntervalSinceNow ?? 0
        let deadline = ContinuousClock.now + .seconds(max(0, remaining))
        return try await downloader.avatar(.init(avatar: access, home: home, deadline: deadline,
            downloadDeadline: deadline, validate: { true }))
    }
    func discard(_ media: MediaReference) async { await downloader.discard(media) }
    func invalidate(_ media: MediaReference, from message: MediaMessageLocation) async {
        await downloader.invalidate(media, from: message)
    }
    func performMaintenance(now: Date = Date()) async throws {
        try await center.maintainCache(maximumEntryCount: cachePolicy.maximumEntryCount, maximumAge: cachePolicy.maximumAge, now: now)
    }
    func close() async throws {
        try await downloader.close()
        try await store.close()
    }
}

/// Seeds through the real publication path, then forbids unexpected network I/O.
actor ResourceMediaSeedBytes: ClientMediaByteTransfer {
    private var bytes: Data?
    init(_ bytes: Data) { self.bytes = bytes }
    func download(target: ClientMediaTransferTarget, destinationURL: URL) throws {
        guard let bytes else { throw CancellationError() }
        self.bytes = nil
        try bytes.write(to: destinationURL)
    }
}
