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

/// Authorizes one byte stream before returning its immutable byte facts.
/// Callers must await close after reads finish, including cancellation and failure.
public protocol ResourceByteServing: Sendable {
    func stream(placementID: UUID, capability: String) async throws -> (
        byteCount: Int64, etag: String, bytes: ResourceByteStream,
        close: @Sendable () async -> Void
    )
}
