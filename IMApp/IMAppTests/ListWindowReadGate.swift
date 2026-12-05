import Foundation
import IMCore
import IMClientKit
@testable import IMApp

/// Holds an already materialized SQLite result, so scrolling can happen after
/// the database snapshot without relying on scheduling delays.
actor ListWindowReadGate {
    private var armed = false
    private var pending: CheckedContinuation<Void, Never>?
    private var readerArrival: CheckedContinuation<Void, Never>?
    private(set) var reads = 0

    func arm() { armed = true; reads = 0 }
    func holdResult() async {
        reads += 1
        guard armed else { return }
        armed = false
        await withCheckedContinuation { continuation in
            pending = continuation
            readerArrival?.resume(); readerArrival = nil
        }
    }
    func waitForRead() async {
        guard pending == nil else { return }
        await withCheckedContinuation { readerArrival = $0 }
    }
    func release() { pending?.resume(); pending = nil }
}

struct GatedConversationWindows: ConversationDataSource {
    let source: GRDBConversationDataSource
    let gate: ListWindowReadGate
    func allConversationSummaries(for userID: String, isArchived: Bool) async throws -> [ConversationListItem] {
        let result = try await source.allConversationSummaries(for: userID, isArchived: isArchived)
        await gate.holdResult()
        return result
    }
    func conversationSummaryPage(for userID: String, isArchived: Bool, before cursor: ClientConversationListCursor?, limit: Int) async throws -> ConversationListPage {
        let result = try await source.conversationSummaryPage(for: userID, isArchived: isArchived, before: cursor, limit: limit)
        await gate.holdResult()
        return result
    }
    func timelineWindow(in roomID: String, for userID: String, around messageID: String, before: Int, after: Int) async throws -> ConversationTimelineLocation {
        try await source.timelineWindow(in: roomID, for: userID, around: messageID, before: before, after: after)
    }
    func timelinePage(in roomID: String, for userID: String, before cursor: ConversationTimelineCursor?, limit: Int) async throws -> ConversationTimelinePage {
        try await source.timelinePage(in: roomID, for: userID, before: cursor, limit: limit)
    }

}

struct GatedContactWindows: ContactsReading {
    let source: ContactsDataSource
    let gate: ListWindowReadGate
    func contactProjectionPage(scope: ContactListScope, matching query: String?, before cursor: ClientRelationshipCursor?, limit: Int, includeTotalCount: Bool) async throws -> ContactProjectionPage {
        let result = try await source.contactProjectionPage(scope: scope, matching: query, before: cursor, limit: limit, includeTotalCount: includeTotalCount)
        await gate.holdResult()
        return result
    }
    func hydrateRelationshipProfiles(for userIDs: [UserID]) async throws {
        try await source.hydrateRelationshipProfiles(for: userIDs)
    }
    func contactProjectionWindow(scope: ContactListScope, matching query: String?, around anchor: ClientRelationshipCursor, limit: Int, precedingCount: Int, includeTotalCount: Bool) async throws -> ContactProjectionWindow {
        let result = try await source.contactProjectionWindow(scope: scope, matching: query, around: anchor, limit: limit, precedingCount: precedingCount, includeTotalCount: includeTotalCount)
        await gate.holdResult()
        return result
    }
}
