import Foundation
import IMClientKit

nonisolated enum ResourceTransferBatchAction: Equatable, Sendable {
    case retry, confirmCancellation
    var capability: ManagedResourceTransferAction {
        switch self { case .retry: .retry; case .confirmCancellation: .retryCancellation }
    }
}

nonisolated struct ResourceTransferBatchResult: Sendable {
    enum Outcome: Sendable { case requested, skipped, failed(String) }
    let items: [(id: ManagedResourceTransferID, outcome: Outcome)]
    var requestedCount: Int { items.filter { if case .requested = $0.outcome { true } else { false } }.count }
    var failedIDs: [ManagedResourceTransferID] { items.compactMap { if case .failed = $0.outcome { $0.id } else { nil } } }
    var skippedCount: Int { items.count - requestedCount - failedIDs.count }
    var failures: [String] { Array(Set(items.compactMap { if case .failed(let text) = $0.outcome { text } else { nil } })).sorted() }
}

extension ResourceManagementService {
    func retryTransfers(_ ids: [ManagedResourceTransferID], action: ResourceTransferBatchAction) async throws -> ResourceTransferBatchResult {
        guard !ids.isEmpty, ids.count <= 100 else { throw ResourceStorageError.invalidRecord }
        var seen = Set<ManagedResourceTransferID>()
        var items: [(ManagedResourceTransferID, ResourceTransferBatchResult.Outcome)] = []
        for id in ids where seen.insert(id).inserted {
            try Task.checkCancellation()
            do {
                // These commands revalidate capabilities in their existing
                // journal transaction and retain the original operation IDs.
                switch action {
                case .retry: try await center.retryTransfer(id)
                case .confirmCancellation: try await center.retryCancellation(id)
                }
                items.append((id, .requested))
            } catch is CancellationError { throw CancellationError() }
            catch ResourceStorageError.closed { throw ResourceStorageError.closed }
            catch ResourceTransferManagementError.actionUnavailable { items.append((id, .skipped)) }
            catch { items.append((id, .failed(ResourceFailure.message(error)))) }
        }
        return .init(items: items)
    }
}
