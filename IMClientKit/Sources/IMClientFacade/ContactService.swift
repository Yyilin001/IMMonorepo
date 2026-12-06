import Foundation
import IMCore
import IMClientRuntime

public enum ContactListScope: Sendable { case friends, incomingRequests, outgoingRequests }
public struct BlockedContactPage: Sendable {
    public let items: [ClientUserBlockProjection]
    public let nextCursor: ClientRelationshipCursor?
}

/// Account-owned contact queries, relationship commands and durable direct conversation opening.
/// Pagination belongs to each caller/window; no selected contact or shared UI cursor lives here.
public final class ContactService: Sendable, PublicIdentityResolving, PublicIdentityPresentationResolving {
    public let accountID: UserID
    public let relationships: RelationshipService
    public let directConversations: DirectConversationService
    private let store: GRDBLocalSyncStore
    private let directory: any PublicIdentityResolving & PublicIdentityPresentationResolving
    private let lifetime = DirectoryLifetime()

    public init(accountID: UserID, store: GRDBLocalSyncStore, social: SocialOperationService,
                direct: DirectRoomOperationService,
                directory: any PublicIdentityResolving & PublicIdentityPresentationResolving) {
        self.accountID = accountID; self.store = store; self.directory = directory
        relationships = .init(service: social, lifetime: lifetime)
        directConversations = .init(service: direct, lifetime: lifetime)
    }
    private func projectionScope(_ scope: ContactListScope) -> ClientRelationshipPageScope {
        switch scope {
        case .friends: .accepted
        case .incomingRequests: .incomingRequests(currentUserID: accountID)
        case .outgoingRequests: .outgoingRequests(currentUserID: accountID)
        }
    }
    public func directorySnapshot() async throws -> [(relationship: ClientRelationshipProjection, identity: PublicIdentity?)] {
        try await lifetime.run { [store] in try await store.contactDirectory() }
    }

    public func page(scope: ContactListScope, matching query: String? = nil,
                     before cursor: ClientRelationshipCursor? = nil, limit: Int = 50,
                     includeTotalCount: Bool = false) async throws -> ClientRelationshipPage {
        let scope = projectionScope(scope)
        return try await lifetime.run { [store] in
            try await store.relationshipPage(scope: scope, matching: query, before: cursor, limit: limit, includeTotalCount: includeTotalCount)
        }
    }
    public func window(scope: ContactListScope, matching query: String? = nil,
                       around anchor: ClientRelationshipCursor, limit: Int = 200,
                       precedingCount: Int = 50) async throws -> ClientRelationshipWindow {
        let scope = projectionScope(scope)
        return try await lifetime.run { [store] in
            try await store.relationshipWindow(scope: scope, matching: query, around: anchor, limit: limit, precedingCount: precedingCount)
        }
    }
    public func blockProjections() async throws -> [ClientUserBlockProjection] {
        try await lifetime.run { [store] in try await store.blocks() }
    }
    public func blocked(before cursor: ClientRelationshipCursor? = nil, limit: Int = 50) async throws -> BlockedContactPage {
        try await lifetime.run { [store] in
            guard (1...100).contains(limit) else { throw DirectoryServiceError.invalidInput }
            let rows = try await store.blocks().filter(\.isBlocked)
                .sorted { $0.targetUserID.rawValue < $1.targetUserID.rawValue }
                .filter { cursor == nil || $0.targetUserID.rawValue > cursor!.targetUserID.rawValue }
            let page = Array(rows.prefix(limit))
            return .init(items: page, nextCursor: rows.count > limit ? page.last.map { .init(updatedAt: $0.updatedAt, targetUserID: $0.targetUserID) } : nil)
        }
    }
    public func resolve(handle: String) async throws -> PublicIdentity {
        try await lifetime.run { [directory] in try await directory.resolve(handle: handle) }
    }
    public func resolveForPresentation(handle: String) async throws -> PublicIdentityLookupSnapshot {
        try await lifetime.run { [directory] in try await directory.resolveForPresentation(handle: handle) }
    }
    public func handlers() -> [OperationWorkDispatcher.Handler] {
        [.init(kind: .relationship) { [relationships] in try await relationships.execute($0) },
         .init(kind: .userBlock) { [relationships] in try await relationships.execute($0) },
         .init(kind: .directRoom) { [directConversations] in try await directConversations.execute($0) }]
    }
    public func close() async { await lifetime.close() }
}
