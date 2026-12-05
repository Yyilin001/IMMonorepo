import Foundation
import IMCore

public struct ResourceVariantSnapshot: Equatable, Sendable {
    public enum LocalState: Equatable, Sendable {
        case needsDownload
        case available(storage: ResourceFileStorage, allocatedBytes: Int64)
        case invalid
    }
    public let descriptor: ResourceVariantDescriptor
    public let isRetained: Bool
    public let localState: LocalState
}

struct ResourceVariantRecord: Sendable {
    let descriptor: ResourceVariantDescriptor
    let fileID: LocalResourceFileID?
    let isRetained: Bool
}
