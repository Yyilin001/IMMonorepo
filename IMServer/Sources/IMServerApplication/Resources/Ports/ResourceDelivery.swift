import Foundation
import IMCore

/// Requested scope bound to an authenticated actor, device and message by the
/// authorization boundary. It never replaces the normal visibility check.
public struct ResourceReadRange: Sendable, Encodable {
    public let byteRange: ResourceByteRange
    public let requestGeneration: UUID
    public let manifestDigest: ResourceChecksum
    package let actor: UserID
    package let device: DeviceID
    package let media: MediaID
    package let message: MediaMessageLocation?
    package let favoriteID: UUID?

    package init(byteRange: ResourceByteRange, requestGeneration: UUID, manifestDigest: ResourceChecksum,
                 actor: UserID, device: DeviceID, media: MediaID, message: MediaMessageLocation?, favoriteID: UUID? = nil) {
        self.byteRange = byteRange
        self.requestGeneration = requestGeneration
        self.manifestDigest = manifestDigest
        self.actor = actor
        self.device = device
        self.media = media
        self.message = message
        self.favoriteID = favoriteID
    }

    package func matches(_ plan: ResourceTransferPlan) -> Bool {
        plan.mode == .httpRangeGet && plan.byteRange == byteRange &&
            plan.blockManifest?.digest == manifestDigest &&
            plan.backgroundDownloadAuthorization?.requestGeneration == requestGeneration
    }
}

/// Construction is restricted to the server authorization boundary, never decoded from an API request.
public struct AuthorizedResourceDelivery: Sendable {
    public let facts: StoredObjectFacts
    public let expiresAt: Date
    public let range: ResourceReadRange?
    package init(facts: StoredObjectFacts, expiresAt: Date, range: ResourceReadRange? = nil) {
        self.facts = facts
        self.expiresAt = expiresAt
        self.range = range
    }
}
public protocol ResourceDelivery: Sendable {
    func issue(_ request: AuthorizedResourceDelivery) async throws -> ResourceTransferPlan
}

extension ResourceTransferPlan {
    /// An adapter cannot widen authorization or substitute different bytes.
    package func validateDownload(facts: StoredObjectFacts, expiresAt: Date, range: ResourceReadRange? = nil, now: Date = Date()) throws {
        let digest = facts.sha256.map { String(format: "%02x", $0) }.joined()
        guard range.map({ $0.matches(self) }) ?? (mode == .httpGet),
              expectedByteCount == (range?.byteRange.byteCount ?? facts.byteCount),
              blockManifest == facts.blockManifest,
              checksum?.value == digest, self.expiresAt <= expiresAt, self.expiresAt > now
        else { throw ResourceProviderError.integrityMismatch }
    }
}


public enum ResourceResponseRange: Equatable, Sendable {
    case full
    case selected(Int64, Int64) // Exclusive upper bound.
    case unsatisfiable
}

public struct ResourceByteResponse: Sendable {
    public let byteCount: Int64
    public let etag: String
    public let range: ResourceResponseRange
    public let bytes: ResourceByteStream
    public let close: @Sendable () async -> Void

    public init(byteCount: Int64, etag: String, range: ResourceResponseRange,
                bytes: ResourceByteStream, close: @escaping @Sendable () async -> Void) {
        self.byteCount = byteCount
        self.etag = etag
        self.range = range
        self.bytes = bytes
        self.close = close
    }
}

/// Evaluate the requested interval against the authenticated immutable version
/// before opening storage. Never serve a prefix of a different version.
public protocol ResourceByteServing: Sendable {
    func stream(placementID: UUID, capability: String,
                select: @Sendable (Int64, String) -> ResourceResponseRange) async throws -> ResourceByteResponse
}

extension ResourceByteServing {
    public func stream(placementID: UUID, capability: String) async throws -> ResourceByteResponse {
        try await stream(placementID: placementID, capability: capability) { _, _ in .full }
    }
}
