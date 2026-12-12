import Foundation
import IMCore

/// The same bounded dimensions travel from local selection to upload request.
public typealias LocalResourceImageDimensions = ResourcePixelDimensions

/// Selection identity is independent of an upload operation and of deduplicated bytes.
public struct LocalResourceAssetID: Hashable, Codable, Sendable {
    public let value: UUID
    public init(_ value: UUID = UUID()) { self.value = value }
}

public enum LocalResourceAssetPurpose: Equatable, Sendable {
    case messageDraft(RoomID)
    case personalAvatar
    case groupAvatar(RoomID)
}

public enum LocalResourceReadContext: Sendable {
    case selection(LocalResourceAssetID)
    case upload(UUID)
    case profileIntent(UUID)
}

/// Namespaces prevent a draft and upload sharing a UUID from deleting each
/// other's claim during the atomic handoff.
enum LocalResourceOriginalConsumer: Sendable {
    case upload(UUID)
    case profileIntent(UUID)
    var id: UUID { switch self { case .upload(let id), .profileIntent(let id): id } }
    var kind: String { switch self { case .upload: "upload"; case .profileIntent: "profileIntent" } }
}

/// Immutable account-local metadata. A local URL is deliberately not persisted.
public struct LocalResourceAsset: Equatable, Sendable, Identifiable {
    public enum Availability: Equatable, Sendable { case importing, local, unavailable }
    public let id: LocalResourceAssetID
    public let displayName: ResourceDisplayName
    public let contentType: ResourceContentType
    public let byteCount: Int64
    public let checksum: ResourceChecksum
    public let purpose: LocalResourceAssetPurpose
    public let availability: Availability
    public let selectionActive: Bool
    public let createdAt: Date
    public let imageDimensions: LocalResourceImageDimensions?
    public let durationMilliseconds: Int64?
    public let previews: ResourceClientPreviews?
    let fileID: LocalResourceFileID?
    let plannedFileID: LocalResourceFileID
}
