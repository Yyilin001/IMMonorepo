import Foundation
import IMCore

/// Immutable range facts only. A retry can rotate its grant and URL without
/// changing the manifest, logical request generation or interval.
struct BackgroundRangeRequest: Equatable, Sendable, Codable {
    let interval: ResourceByteRange
    let generation: UUID
    let manifestDigest: ResourceChecksum

    init?(_ grant: ResourceBackgroundDownloadAuthorization) {
        guard let interval = grant.byteRange, let generation = grant.requestGeneration,
              let manifestDigest = grant.manifestDigest else { return nil }
        self.interval = interval
        self.generation = generation
        self.manifestDigest = manifestDigest
    }

    func matches(_ manifest: ResourceBlockManifest) -> Bool {
        manifest.digest == manifestDigest && manifest.containsWholeBlocks(interval)
    }
}

/// Persistable task identity and immutable bytes, without any object URL or header.
struct BackgroundDownloadTask: Equatable, Sendable {
    let id: UUID
    let sessionID: UUID
    let identifier: Int
    let grantID: UUID
    let range: BackgroundRangeRequest?
    let objectByteCount: Int64
    let expectedByteCount: Int64
    let checksum: ResourceChecksum
    let originDigest: String
    let expiresAtMilliseconds: Int64
    var expiresAt: Date { Date(timeIntervalSince1970: Double(expiresAtMilliseconds) / 1_000) }

    init(id: UUID, sessionID: UUID, identifier: Int, grantID: UUID, expectedByteCount: Int64,
         checksum: ResourceChecksum, originDigest: String, expiresAtMilliseconds: Int64,
         range: BackgroundRangeRequest? = nil, objectByteCount: Int64? = nil) throws {
        guard identifier >= 0, expectedByteCount > 0, expectedByteCount <= 512 * 1_024 * 1_024,
              originDigest.utf8.count == 64,
              originDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              expiresAtMilliseconds > 0
        else { throw BackgroundTransferError.mappingConflict }
        self.id = id; self.sessionID = sessionID; self.identifier = identifier; self.grantID = grantID
        let total = objectByteCount ?? expectedByteCount
        guard expectedByteCount == (range?.interval.byteCount ?? total),
              (range?.interval.upperBound ?? 0) < total, total <= ResourceBlockManifest.maximumByteCount
        else { throw BackgroundTransferError.mappingConflict }
        self.range = range; self.objectByteCount = total
        self.expectedByteCount = expectedByteCount; self.checksum = checksum
        self.originDigest = originDigest; self.expiresAtMilliseconds = expiresAtMilliseconds
    }
}

struct BackgroundDownloadJob: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case preparing
        case paused
        case pausing(BackgroundDownloadTask?)
        case transferring(BackgroundDownloadTask)
        case downloaded(BackgroundDownloadTask)
        case cancelled(BackgroundDownloadTask?)
    }
    let id: UUID
    let mediaID: MediaID
    let message: MediaMessageLocation?
    let state: State
    let attemptCount: Int
    let retryAtMilliseconds: Int64
    let priority: NetworkWorkPriority
    let range: BackgroundRangeRequest?
    init(id: UUID, mediaID: MediaID, message: MediaMessageLocation?, state: State,
         attemptCount: Int = 0, retryAtMilliseconds: Int64 = 0, priority: NetworkWorkPriority = .interactive,
         range: BackgroundRangeRequest? = nil) {
        self.range = range
        self.id = id; self.mediaID = mediaID; self.message = message; self.state = state
        self.attemptCount = attemptCount; self.retryAtMilliseconds = retryAtMilliseconds
        self.priority = priority
    }
}
