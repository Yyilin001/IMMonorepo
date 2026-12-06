import Foundation
import IMClientKit
import IMCore

struct ContactListItem: Identifiable, Equatable, Sendable {
    enum Relationship: Equatable, Sendable {
        case friend
        case incomingRequest
        case outgoingRequest
    }

    let userID: UserID
    let publicIdentity: PublicIdentity?
    let relationship: Relationship
    let updatedAt: Date

    var id: String { userID.rawValue }
    var displayName: String { publicIdentity?.displayName ?? "资料暂不可用" }
    var handle: String? { publicIdentity?.handle.description }
}

struct ContactProjection: Sendable {
    let userID: UserID
    let state: RelationshipState
    let requestedByUserID: UserID?
    let updatedAt: Date
    let publicIdentity: PublicIdentity?
}

protocol ContactsReading: Sendable {
    func directory() async throws -> [ContactProjection]
    func hydrateRelationshipProfiles(for userIDs: [UserID]) async throws
}

/// 将客户端库 的关系和资料投影组合为 iOS 联系人页面模型。
///
/// 资料读取器只会收到关系授权上下文，因此无法把一组标识变成全局资料目录。
struct ContactsDataSource: ContactsReading {
    private let contacts: ContactService
    private let profiles: ProfileRepository

    init(contacts: ContactService, profiles: ProfileRepository) {
        self.contacts = contacts
        self.profiles = profiles
    }

    func directory() async throws -> [ContactProjection] {
        try await contacts.directorySnapshot().map { row in
            let relationship = row.relationship
            return ContactProjection(userID: relationship.targetUserID, state: relationship.state,
                requestedByUserID: relationship.requestedByUserID, updatedAt: relationship.updatedAt,
                publicIdentity: row.identity)
        }
    }

    func hydrateRelationshipProfiles(for userIDs: [UserID]) async throws {
        let unique = Array(Set(userIDs)).sorted()
        for chunkStart in stride(from: 0, to: unique.count, by: ProfileViewLookupLimits.maximumKeys) {
            try Task.checkCancellation()
            let upperBound = min(chunkStart + ProfileViewLookupLimits.maximumKeys, unique.count)
            _ = try await profiles.hydrate(unique[chunkStart..<upperBound].map {
                .init(userID: $0, context: .relationship)
            })
        }
    }
}
