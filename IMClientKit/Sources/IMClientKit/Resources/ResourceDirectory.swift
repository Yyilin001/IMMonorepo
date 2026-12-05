import Foundation
import IMCore

public enum ResourceReferenceContext: Hashable, Sendable {
    case message(MediaMessageLocation, ordinal: Int)
    case userAvatar(UserID)
    case groupAvatar(RoomID)
}

public struct ResourceDirectoryEntry: Equatable, Sendable {
    public enum LocalState: String, Sendable { case available, needsDownload, invalid }
    public let descriptor: ResourceDescriptor
    public let indexedAt: Date
    public let referenceCount: Int
    public let isRetained: Bool
    public let localState: LocalState
}

public struct ResourceDirectoryCursor: Equatable, Sendable {
    public let indexedAt: Date
    public let key: ResourceKey
}

public struct ResourceDirectoryPage: Equatable, Sendable {
    public let entries: [ResourceDirectoryEntry]
    public let nextCursor: ResourceDirectoryCursor?
    public let isIndexing: Bool
    public init(entries: [ResourceDirectoryEntry], nextCursor: ResourceDirectoryCursor?, isIndexing: Bool = false) {
        self.entries = entries; self.nextCursor = nextCursor; self.isIndexing = isIndexing
    }
}
