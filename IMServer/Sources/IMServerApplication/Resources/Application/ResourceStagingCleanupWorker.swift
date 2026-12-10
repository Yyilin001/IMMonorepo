import Foundation
import IMCore

package struct ResourceStagingCleanupClaim: Sendable {
    package let sessionID: UUID
    package let token: UUID
    package let source: Result<(request: ResourceUploadRequest, binding: StorageBinding), any Error>
    package init(sessionID: UUID, token: UUID,
                 source: Result<(request: ResourceUploadRequest, binding: StorageBinding), any Error>) {
        self.sessionID = sessionID; self.token = token; self.source = source
    }
}

package protocol ResourceStagingCleanupPersistence: Sendable {
    func claim(limit: Int) async throws -> [ResourceStagingCleanupClaim]
    func complete(_ claim: ResourceStagingCleanupClaim) async throws
    func retry(_ claim: ResourceStagingCleanupClaim) async throws
}

/// Independent of the user's session and of the scan/recovery queues. A successful
/// publication owns this cleanup until every issued upload key is durably fenced.
public struct ResourceStagingCleanupWorker: Sendable {
    private let persistence: any ResourceStagingCleanupPersistence
    private let service: ResourceService
    private let timeout: Duration

    package init(persistence: any ResourceStagingCleanupPersistence, service: ResourceService,
                 timeout: Duration = .seconds(120)) {
        self.persistence = persistence; self.service = service; self.timeout = timeout
    }

    @discardableResult
    public func runOnce(limit: Int = 16) async throws -> Int {
        guard (1...100).contains(limit), timeout > .zero, timeout <= .seconds(120) else { throw ResourceProviderError.configurationInvalid }
        // Claim one item at a time so later leases cannot expire while earlier I/O runs.
        var claimed = 0
        for _ in 0..<limit {
            try Task.checkCancellation()
            guard let claim = try await persistence.claim(limit: 1).first else { break }
            claimed += 1
            do {
                let source = try claim.source.get()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await service.cleanupStaging(request: source.request, binding: source.binding) }
                    group.addTask {
                        try await Task.sleep(for: timeout)
                        throw ResourceProviderError.temporarilyUnavailable
                    }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
                try Task.checkCancellation()
                try await persistence.complete(claim)
            } catch is CancellationError {
                // The owned work has drained. The durable five-minute lease allows
                // a new process to recover even if cancellation also stops database I/O.
                throw CancellationError()
            } catch {
                try await persistence.retry(claim)
            }
        }
        return claimed
    }
}
