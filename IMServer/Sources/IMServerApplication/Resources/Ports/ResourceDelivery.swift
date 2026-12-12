import Foundation
import IMCore

/// Construction is restricted to the server authorization boundary, never decoded from an API request.
public struct AuthorizedResourceDelivery: Sendable {
    public let facts: StoredObjectFacts
    public let expiresAt: Date
    package init(facts: StoredObjectFacts, expiresAt: Date) { self.facts=facts;self.expiresAt=expiresAt }
}
public protocol ResourceDelivery: Sendable {
    func issue(_ request: AuthorizedResourceDelivery) async throws -> ResourceTransferPlan
}

extension ResourceTransferPlan {
    /// An adapter cannot widen authorization or substitute different bytes.
    package func validateDownload(facts: StoredObjectFacts, expiresAt: Date, now: Date = Date()) throws {
        let digest = facts.sha256.map { String(format: "%02x", $0) }.joined()
        guard mode == .httpGet, expectedByteCount == facts.byteCount,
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
