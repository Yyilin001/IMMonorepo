import Foundation
import IMCore
import IMClientRuntime

/// Account-store search facade. Requests carry their own cursor, so separate windows
/// never replace one another's query. The existing index owns generation and privacy rules.
public actor SearchService {
    private let store: GRDBLocalSyncStore
    private let operations = ResourceOperationScope(limit: 128)
    private var closed = false
    private var closing: Task<Void, Never>?

    public init(store: GRDBLocalSyncStore) { self.store = store }

    public func search(_ request: MessageSearchRequest) async throws -> MessageSearchPage {
        try await perform { [store] in try await store.messageSearch.searchMessages(request) }
    }
    public func conversationContext(in room: RoomID) async throws -> ClientConversationLookupContext? {
        try await perform { [store] in try await store.conversationLookupContexts(for: [room])[room] }
    }
    public func progress() async throws -> MessageSearchIndexProgress {
        try await perform { [store] in try await store.messageSearch.messageSearchIndexProgress() }
    }
    public func updates() async -> AsyncThrowingStream<MessageSearchIndexSnapshot, any Error> {
        guard !closed else {
            return AsyncThrowingStream { $0.finish(throwing: MessageSearchError.closed) }
        }
        // The index itself owns and drains every subscriber on close.
        return await store.messageSearch.messageSearchIndexUpdates()
    }
    public func startIndexing() async { guard !closed else { return }; await store.messageSearch.startIndexing() }
    public func stopIndexing() async { await store.messageSearch.stopIndexing() }
    private func perform<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        guard !closed else { throw MessageSearchError.closed }
        let value = try await operations.run(body)
        guard !closed else { throw MessageSearchError.closed }
        try Task.checkCancellation()
        return value
    }
    public func close() async {
        if let closing { await closing.value; return }
        closed = true
        let task = Task { [operations, store] in
            await operations.close()
            await store.messageSearch.close()
        }
        closing = task; await task.value
    }
}
