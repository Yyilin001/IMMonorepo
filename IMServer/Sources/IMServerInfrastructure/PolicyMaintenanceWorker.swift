import Foundation
import IMServerApplication

package struct PolicyPublicationReport: Sendable {
    package let scanned: Int
    package let attempted: Int
    package let published: Int
    package let failed: Int
    package let exhausted: Bool
}

/// At-least-once revision notifications, independent of the authorization drain.
/// The sink must durably apply/deduplicate operation identity before returning.
package actor PostgresPolicyOutboxPublisher {
    package typealias Deliver = @Sendable (PolicyCommitNotification) async throws -> Void
    private let journal: PostgresPolicyAuthorizationJournal
    private let ownsScope: @Sendable (String) -> Bool
    private let deliver: Deliver
    private let limit: Int
    private let scanLimit: Int
    private var cursor: PolicyJournalCursor?
    private var scanUpper: PolicyJournalCursor?
    private var root: (id: UUID, task: Task<PolicyPublicationReport, any Error>)?
    private var closed = false
    package init(journal: PostgresPolicyAuthorizationJournal, limit: Int = 128, scanLimit: Int = 512,
        ownsScope: @escaping @Sendable (String) -> Bool, deliver: @escaping Deliver) {
        precondition((1...128).contains(limit) && (1...4096).contains(scanLimit))
        self.journal = journal; self.limit = limit; self.scanLimit = scanLimit
        self.ownsScope = ownsScope; self.deliver = deliver
    }
    package func runOnce() async throws -> PolicyPublicationReport {
        try Task.checkCancellation()
        guard !closed else { throw PolicyAuthorizationLifecycleError.closed }
        if let root { return try await root.task.value }
        let id = UUID()
        let task = Task.detached {
            let result: Result<PolicyPublicationReport, any Error>
            do { result = .success(try await self.publish()) } catch { result = .failure(error) }
            await self.finished(id)
            return try result.get()
        }
        root = (id, task)
        return try await task.value
    }
    private func publish() async throws -> PolicyPublicationReport {
        var upper = scanUpper
        if upper == nil { upper = try await journal.pendingPublicationHighWater() }
        guard let upper else { return .init(scanned: 0, attempted: 0, published: 0, failed: 0, exhausted: true) }
        var nextCursor = cursor, scanned = 0, exhausted = false
        var candidates: [PolicyCommitNotification] = []
        while scanned < scanLimit, candidates.count < limit {
            let page = try await journal.pendingPublicationPage(after: nextCursor, through: upper, limit: min(128, scanLimit - scanned))
            var consumed = 0
            for entry in page.entries {
                consumed += 1; scanned += 1; nextCursor = entry.cursor
                if ownsScope(entry.notification.scopeKey) { candidates.append(entry.notification) }
                if candidates.count == limit { break }
            }
            if consumed == page.entries.count, !page.hasMore { exhausted = true; nextCursor = nil; break }
        }
        cursor = nextCursor
        scanUpper = exhausted ? nil : upper
        let journal = journal, deliver = deliver
        let published = await withTaskGroup(of: Bool.self) { group in
            var next = 0, published = 0
            func enqueue(_ notification: PolicyCommitNotification) {
                group.addTask {
                    do {
                        try await deliver(notification)
                        try await journal.markPublished(notification)
                        return true
                    } catch { return false }
                }
            }
            while next < min(8, candidates.count) { enqueue(candidates[next]); next += 1 }
            while let succeeded = await group.next() {
                if succeeded { published += 1 }
                if next < candidates.count { enqueue(candidates[next]); next += 1 }
            }
            return published
        }
        return .init(scanned: scanned, attempted: candidates.count, published: published,
            failed: candidates.count - published, exhausted: exhausted)
    }
    private func finished(_ id: UUID) { if root?.id == id { root = nil } }
    package func pressure() -> (closed: Bool, active: Bool) { (closed, root != nil) }
    package func shutdown() async {
        closed = true
        if let root { _ = await root.task.result }
    }
}

package struct PolicyMaintenanceReport: Sendable {
    package let recovery: PolicyRecoveryReport?
    package let publication: PolicyPublicationReport?
    package var failed: Bool { recovery == nil || publication == nil || recovery!.failed > 0 || publication!.failed > 0 }
}

/// One owned periodic task, coalesced manual ticks, and retained actual roots.
/// Stop this before closing owners, transport clients or database resources.
package actor PolicyMaintenanceWorker {
    private let owners: PostgresPolicyOwnerDirectory
    private let publisher: PostgresPolicyOutboxPublisher
    private let interval: Duration
    private let limit: Int
    private let scanLimit: Int
    private var loop: Task<Void, Never>?
    private let report: @Sendable (PolicyMaintenanceReport) -> Void
    private var root: (id: UUID, task: Task<PolicyMaintenanceReport, Never>)?
    private var closed = false
    package init(owners: PostgresPolicyOwnerDirectory, publisher: PostgresPolicyOutboxPublisher,
        interval: Duration = .seconds(1), limit: Int = 128, scanLimit: Int = 512,
        report: @escaping @Sendable (PolicyMaintenanceReport) -> Void = { _ in }) {
        precondition(interval > .zero && interval <= .seconds(60))
        precondition((1...128).contains(limit) && (1...4096).contains(scanLimit))
        self.owners = owners; self.publisher = publisher; self.interval = interval
        self.limit = limit; self.scanLimit = scanLimit
        self.report = report
    }
    package func start() throws {
        guard !closed else { throw PolicyAuthorizationLifecycleError.closed }
        guard loop == nil else { return }
        let interval = interval, report = report
        let (seconds, attoseconds) = interval.components
        let totalMilliseconds = seconds * 1_000 + attoseconds / 1_000_000_000_000_000
        let initialCadence: AdaptiveWorkerCadence?
        if totalMilliseconds >= 1 {
            let minMs = Int(min(totalMilliseconds, 60_000))
            let maxIdleMs = max(minMs, min(5_000, minMs * 5))
            initialCadence = AdaptiveWorkerCadence(
                minimumIntervalMilliseconds: minMs,
                maximumIdleIntervalMilliseconds: maxIdleMs
            )
        } else {
            initialCadence = nil
        }
        loop = Task.detached {
            var cadence = initialCadence
            while !Task.isCancelled {
                var didWork = false
                if let value = try? await self.runOnce() {
                    report(value)
                    let recoveryWorked = value.recovery.map {
                        $0.attempted > 0 || $0.scanned > 0 || !$0.exhausted
                    } ?? false
                    let publicationWorked = value.publication.map {
                        $0.attempted > 0 || $0.scanned > 0 || !$0.exhausted
                    } ?? false
                    didWork = recoveryWorked || publicationWorked
                }
                let delay = cadence?.delayAfterPass(didWork: didWork) ?? interval
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }
    package func runOnce() async throws -> PolicyMaintenanceReport {
        try Task.checkCancellation()
        guard !closed else { throw PolicyAuthorizationLifecycleError.closed }
        if let root { return await root.task.value }
        let id = UUID(), owners = owners, publisher = publisher, limit = limit, scanLimit = scanLimit
        let task = Task.detached {
            // Committed notifications can progress while an unrelated pending
            // command is waiting for an actual room revocation boundary.
            async let recovery = try? owners.recoverPending(limit: limit, scanLimit: scanLimit)
            async let publication = try? publisher.runOnce()
            let report = await PolicyMaintenanceReport(recovery: recovery, publication: publication)
            await self.finished(id)
            return report
        }
        root = (id, task)
        return await task.value
    }
    private func finished(_ id: UUID) { if root?.id == id { root = nil } }
    package func pressure() -> (closed: Bool, active: Bool, started: Bool) { (closed, root != nil, loop != nil) }
    package func shutdown() async {
        closed = true
        loop?.cancel()
        if let root { _ = await root.task.value }
        if let loop { await loop.value }
        loop = nil
        await publisher.shutdown()
    }
}
