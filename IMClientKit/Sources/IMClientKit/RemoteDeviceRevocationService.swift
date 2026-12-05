import Foundation
import IMCore

public enum RemoteDeviceRevocationJournalError: Error, Sendable { case locked, unavailable, corrupt, capacityExceeded, confirmationExpired, conflictingPending, invalidOwner }
public protocol RemoteDeviceRevocationMetadataStoring: Sendable {
    func read() throws -> Data?
    func write(_ data: Data) throws
}
public struct RemoteDeviceRevocationRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID { command.operationID }
    public let command: RemoteDeviceRevocationCommand
    public fileprivate(set) var receipt: RemoteDeviceRevocationReceipt?
    public fileprivate(set) var unknown: Bool
    public fileprivate(set) var needsAttention: Bool
    fileprivate var attempts: Int
    fileprivate var roundEndsAt: Date
    fileprivate var nextActionAt: Date
}
/// One account activation owns this security queue. Restart never restores submit authorization.
public actor RemoteDeviceRevocationService {
    private let accountID: UserID
    private let deviceID: DeviceID
    private let storage: any RemoteDeviceRevocationMetadataStoring
    private let client: any RemoteDeviceRevocationClient
    private var records: [RemoteDeviceRevocationRecord]?
    private var submitDeadlines: [UUID: ContinuousClock.Instant] = [:]
    private var roundDeadlines: [UUID: ContinuousClock.Instant] = [:]
    private var observed: (RemoteDeviceRevocationBaseline, ContinuousClock.Instant)?
    private var subscribers: [UUID: AsyncStream<[RemoteDeviceRevocationRecord]>.Continuation] = [:]
    private var wake: AsyncStream<Void>.Continuation?
    private var running = false
    private var closed = false
    public init(accountID: UserID, currentDeviceID: DeviceID, storage: any RemoteDeviceRevocationMetadataStoring, client: any RemoteDeviceRevocationClient) {
        self.accountID = accountID; deviceID = currentDeviceID; self.storage = storage; self.client = client
    }
    public func readBaseline() async throws -> RemoteDeviceRevocationBaseline {
        guard !closed else { throw CancellationError() }
        let baseline = try await client.baseline()
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        guard baseline.actorUserID == accountID, baseline.currentDeviceID == deviceID else { throw RemoteDeviceRevocationJournalError.invalidOwner }
        let remaining = min(120, Double(baseline.expiresAtMilliseconds) / 1_000 - Date().timeIntervalSince1970)
        guard remaining > 0 else { throw RemoteDeviceRevocationJournalError.confirmationExpired }
        observed = (baseline, ContinuousClock.now.advanced(by: .milliseconds(Int64(remaining * 1_000))))
        return baseline
    }
    public func enqueue(_ command: RemoteDeviceRevocationCommand) throws {
        guard !closed else { throw CancellationError() }
        try load()
        guard let observed, observed.0 == command.baseline, ContinuousClock.now < observed.1,
              Date().timeIntervalSince1970 * 1_000 < Double(command.firstSubmissionDeadlineMilliseconds),
              command.baseline.actorUserID == accountID, command.baseline.currentDeviceID == deviceID else { throw RemoteDeviceRevocationJournalError.confirmationExpired }
        var updated = records!
        if let existing = updated.first(where: { $0.id == command.operationID }) {
            guard existing.command == command else { throw RemoteDeviceRevocationJournalError.corrupt }; return
        }
        let targets = Set(command.targetDeviceIDs)
        guard !updated.contains(where: { $0.receipt == nil && !Set($0.command.targetDeviceIDs).isDisjoint(with: targets) }) else { throw RemoteDeviceRevocationJournalError.conflictingPending }
        guard updated.filter({ $0.receipt == nil }).count < 8 else { throw RemoteDeviceRevocationJournalError.capacityExceeded }
        // Keep a small terminal history; unknown metadata is never evicted.
        let terminals = updated.filter { $0.receipt != nil }.suffix(8)
        updated = updated.filter { $0.receipt == nil } + Array(terminals)
        updated.append(.init(command: command, receipt: nil, unknown: false, needsAttention: false, attempts: 0, roundEndsAt: Date().addingTimeInterval(60), nextActionAt: Date()))
        try persist(updated)
        roundDeadlines[command.operationID] = .now.advanced(by: .seconds(60))
        submitDeadlines[command.operationID] = observed.1
        wake?.yield(())
    }
    public func resume(_ id: UUID) throws {
        guard !closed else { throw CancellationError() }
        try load(); guard let index = records!.firstIndex(where: { $0.id == id && $0.receipt == nil }) else { return }
        var updated = records!; updated[index].needsAttention = false; updated[index].attempts = 0; updated[index].roundEndsAt = Date().addingTimeInterval(60)
        updated[index].nextActionAt = max(updated[index].nextActionAt, Date())
        // Explicit continuation permits only original proof/query-close, not new authorization.
        submitDeadlines[id] = nil; roundDeadlines[id] = .now.advanced(by: .seconds(60)); try persist(updated); wake?.yield(())
    }
    public func updates() throws -> AsyncStream<[RemoteDeviceRevocationRecord]> {
        guard !closed else { throw CancellationError() }
        try load(); guard subscribers.count < 8 else { throw RemoteDeviceRevocationJournalError.capacityExceeded }
        let id = UUID(); let pair = AsyncStream<[RemoteDeviceRevocationRecord]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = pair.continuation; pair.continuation.yield(records!)
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        return pair.stream
    }
    /// Invalidates this activation without deleting original security intents or proofs.
    /// The account runtime still owns cancellation and draining of any physical request.
    public func close() {
        closed = true
        observed = nil
        submitDeadlines.removeAll()
        wake?.finish()
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }
    private func removeSubscriber(_ id: UUID) { subscribers[id] = nil }
    private func load() throws {
        guard records == nil else { return }
        let data = try storage.read()
        guard (data?.count ?? 0) <= 524_288 else { throw RemoteDeviceRevocationJournalError.corrupt }
        let decoded = try data.map { try JSONDecoder().decode([RemoteDeviceRevocationRecord].self, from: $0) } ?? []
        guard decoded.count <= 16, decoded.filter({ $0.receipt == nil }).count <= 8, Set(decoded.map(\.id)).count == decoded.count,
              decoded.allSatisfy({ $0.command.baseline.actorUserID == accountID && $0.command.baseline.currentDeviceID == deviceID && $0.attempts >= 0 && $0.attempts <= 5 && ($0.receipt?.validates($0.command) ?? true) }) else { throw RemoteDeviceRevocationJournalError.corrupt }
        records = decoded
        for record in decoded where record.receipt == nil {
            let remaining = max(0, min(60, record.roundEndsAt.timeIntervalSinceNow))
            roundDeadlines[record.id] = .now.advanced(by: .milliseconds(Int64(remaining * 1_000)))
        }
    }
    private func persist(_ updated: [RemoteDeviceRevocationRecord]) throws {
        let bytes = try JSONEncoder().encode(updated)
        guard bytes.count <= 524_288 else { throw RemoteDeviceRevocationJournalError.capacityExceeded }
        try storage.write(bytes); records = updated
        for continuation in subscribers.values { continuation.yield(updated) }
    }
    public func run() async throws {
        guard !closed else { throw CancellationError() }
        guard !running else { throw RemoteDeviceRevocationJournalError.unavailable }
        running = true; defer { running = false; wake?.finish(); wake = nil }
        try load()
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1)); wake = pair.continuation
        var iterator = pair.stream.makeAsyncIterator()
        while !Task.isCancelled && !closed {
            var expired = records!
            for index in expired.indices where expired[index].receipt == nil && !expired[index].needsAttention {
                if Date() >= expired[index].roundEndsAt || roundDeadlines[expired[index].id].map({ ContinuousClock.now >= $0 }) != false { expired[index].needsAttention = true }
            }
            if expired != records! { try persist(expired) }
            if let record = records!.first(where: { $0.receipt == nil && !$0.needsAttention && $0.nextActionAt <= Date() }) { try await execute(record.id); continue }
            let due = records!.filter { $0.receipt == nil && !$0.needsAttention }.map(\.nextActionAt).min()
            let timer = due.map { date in Task { let delay = max(0, min(60, date.timeIntervalSinceNow)); try? await Task.sleep(for: .milliseconds(Int64(delay * 1_000))); if !Task.isCancelled { pair.continuation.yield(()) } } }
            _ = await iterator.next(); timer?.cancel()
            try Task.checkCancellation()
        }
        throw CancellationError()
    }
    private func schedule(_ record: inout RemoteDeviceRevocationRecord, serverFloor: Date?) {
        let now = Date()
        let next = NetworkWorkPolicy.commandRecovery.nextAttempt(now: now,
            startedAt: record.roundEndsAt.addingTimeInterval(-60), attemptsCompleted: record.attempts,
            randomUnit: Double.random(in: 0...1), serverRetryNotBefore: serverFloor)
        record.nextActionAt = max(next ?? now, serverFloor ?? now)
        record.needsAttention = next == nil || roundDeadlines[record.id].map({ ContinuousClock.now >= $0 }) != false
    }
    private func execute(_ id: UUID) async throws {
        guard let index = records!.firstIndex(where: { $0.id == id }) else { return }
        var updated = records!; var record = updated[index]
        if record.attempts >= 5 || Date() >= record.roundEndsAt || roundDeadlines[id].map({ ContinuousClock.now >= $0 }) != false { record.needsAttention = true; updated[index] = record; try persist(updated); return }
        let canSubmit = !record.unknown && submitDeadlines[id].map({ ContinuousClock.now < $0 }) == true && Date().timeIntervalSince1970 * 1_000 < Double(record.command.firstSubmissionDeadlineMilliseconds)
        record.unknown = true; record.attempts += 1; updated[index] = record
        try persist(updated) // Write ahead before any physical request.
        let result: RemoteDeviceRevocationResult
        do {
            let frozen = record.command
            var deadline = min(roundDeadlines[id]!, ContinuousClock.now.advanced(by: .seconds(15)))
            if canSubmit {
                let wallRemaining = max(0, min(120, Double(frozen.firstSubmissionDeadlineMilliseconds) / 1_000 - Date().timeIntervalSince1970))
                deadline = min(deadline, submitDeadlines[id]!, .now.advanced(by: .milliseconds(Int64(wallRemaining * 1_000))))
            }
            result = try await HTTPRequestDeadline.run(until: deadline, service: "deviceSessions", certainty: .outcomeUnknown) { [client] in
                if canSubmit { return try await client.submit(frozen) }
                return try await client.recover(frozen, action: .closeIfAbsent)
            }
        } catch {
            // A replacement activation may already own this metadata store.
            // Leave the write-ahead unknown record for its original-ID recovery.
            guard !closed else { throw CancellationError() }
            try Task.checkCancellation()
            guard let current = records!.firstIndex(where: { $0.id == id }) else { throw error }
            var next = records!
            schedule(&next[current], serverFloor: (error as? HTTPFailure)?.retryAfter)
            if error is CancellationError { next[current].needsAttention = true }
            try persist(next)
            if error is CancellationError { throw error }
            return
        }
        guard !closed else { throw CancellationError() }
        try Task.checkCancellation()
        guard let current = records!.firstIndex(where: { $0.id == id }) else { throw RemoteDeviceRevocationJournalError.corrupt }
        var next = records!
        switch result {
        case .receipt(let receipt):
            guard receipt.validates(record.command) else { throw RemoteDeviceRevocationJournalError.corrupt }
            next[current].receipt = receipt; next[current].needsAttention = false; submitDeadlines[id] = nil
        case .unresolved:
            schedule(&next[current], serverFloor: nil)
        case .fingerprintConflict: next[current].needsAttention = true
        }
        try persist(next)
    }
}
