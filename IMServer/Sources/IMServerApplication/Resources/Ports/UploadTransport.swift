import Foundation
import IMCore

/// Sessions pin this binding at allocation; targets are never persisted.
public struct ResourceTransportCapabilities: Sendable {
    public let modes: [ResourceTransferMode]
    public let maximumBytes: Int64
    public init(modes: [ResourceTransferMode], maximumBytes: Int64) { self.modes=modes;self.maximumBytes=maximumBytes }
}
public protocol UploadTransport: Sendable {
    var binding: StorageBinding { get }
    var capabilities: ResourceTransportCapabilities { get }
    func plan(mode: ResourceTransferMode, mediaID: MediaID, contentType: String, byteCount: Int64, checksum: ResourceChecksum, expiresAt: Date) async throws -> ResourceTransferPlan
    func completedBytes(mediaID: MediaID, byteCount: Int64) async throws -> ResourceByteStream
    func importBytes(mediaID: MediaID, contentType: String, byteCount: Int64, bytes: ResourceByteStream) async throws
    func abort(mediaID: MediaID) async throws
}

/// Native part storage is authoritative. Missing part targets are fresh leases;
/// part receipts identify immutable provider objects, never signed URLs.
public protocol MultipartUploadTransport: UploadTransport {
    var maximumParts: Int { get }
    func partPlans(mediaID: MediaID, contentType: String, byteCount: Int64, checksum: ResourceChecksum,
                   requestedParts: [Int], expiresAt: Date) async throws -> [ResourceTransferPlan]
    func confirmedParts(mediaID: MediaID, byteCount: Int64, checksum: ResourceChecksum) async throws -> [ResourceUploadPart]
    func completedParts(mediaID: MediaID, byteCount: Int64, checksum: ResourceChecksum,
                        parts: [ResourceUploadPart]) async throws -> ResourceByteStream
    func abortParts(mediaID: MediaID, byteCount: Int64, checksum: ResourceChecksum) async throws
}

/// Explicit delegation support: exact immutable whole attachments or parts, finite signed leases,
/// and a native PUT ingress which never redirects. No presentation/control lease is reused.
public protocol BackgroundUploadTransport: UploadTransport {
    func backgroundPlans(mode: ResourceTransferMode, mediaID: MediaID, contentType: String, byteCount: Int64,
        checksum: ResourceChecksum, requestedParts: [Int], sessionID: MediaUploadSessionID,
        generation: Int64, issuedAt: Date, expiresAt: Date) async throws -> [ResourceTransferPlan]
}

/// A provider that can promote immutable staged bytes without proxying a PUT
/// through the application. The resulting digest must be independently verified.
public protocol NativeUploadPublishing: UploadTransport {
    func publish(mediaID: MediaID, parts: [ResourceUploadPart], expected: StoredObjectFacts) async throws -> StoredObjectFacts
}
