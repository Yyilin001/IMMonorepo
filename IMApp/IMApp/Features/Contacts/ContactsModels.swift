import Foundation
import IMClientKit
import IMCore

struct ContactListItem: Identifiable, Sendable {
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

struct ContactProjectionPage: Sendable {
    let projections: [ContactProjection]
    let nextCursor: ClientRelationshipCursor?
    let totalCount: Int?
}

struct ContactProjectionWindow: Sendable {
    let page: ContactProjectionPage
    let anchorID: String?
    let hasEarlier: Bool
}

protocol ContactsReading: Sendable {
    func contactProjectionPage(
        scope: ContactListScope,
        matching query: String?,
        before cursor: ClientRelationshipCursor?,
        limit: Int,
        includeTotalCount: Bool
    ) async throws -> ContactProjectionPage
    func contactProjectionWindow(
        scope: ContactListScope, matching query: String?, around anchor: ClientRelationshipCursor,
        limit: Int, precedingCount: Int, includeTotalCount: Bool
    ) async throws -> ContactProjectionWindow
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

    func contactProjectionPage(
        scope: ContactListScope,
        matching query: String?,
        before cursor: ClientRelationshipCursor?,
        limit: Int,
        includeTotalCount: Bool
    ) async throws -> ContactProjectionPage {
        let page = try await contacts.page(scope: scope, matching: query, before: cursor,
            limit: limit, includeTotalCount: includeTotalCount)
        return try await projectionPage(page)
    }

    func contactProjectionWindow(
        scope: ContactListScope, matching query: String?, around anchor: ClientRelationshipCursor,
        limit: Int, precedingCount: Int, includeTotalCount: Bool
    ) async throws -> ContactProjectionWindow {
        let window = try await contacts.window(scope: scope, matching: query, around: anchor,
            limit: limit, precedingCount: precedingCount)
        let page = try await projectionPage(window.page)
        let total = includeTotalCount
            ? try await contacts.page(scope: scope, matching: query, limit: 1, includeTotalCount: true).totalCount
            : nil
        return .init(
            page: .init(projections: page.projections, nextCursor: page.nextCursor, totalCount: total),
            anchorID: window.anchor?.targetUserID.rawValue,
            hasEarlier: window.hasEarlier
        )
    }

    private func projectionPage(_ page: ClientRelationshipPage) async throws -> ContactProjectionPage {
        let profileViews = try await profiles.profileViews(userIDs: page.relationships.map(\.targetUserID))
        let projections: [ContactProjection] = page.relationships.map {
            ContactProjection(
                userID: $0.targetUserID,
                state: $0.state,
                requestedByUserID: $0.requestedByUserID,
                updatedAt: $0.updatedAt,
                publicIdentity: profileViews[$0.targetUserID]?.publicIdentity
            )
        }
        return .init(projections: projections, nextCursor: page.nextCursor, totalCount: page.totalCount)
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
