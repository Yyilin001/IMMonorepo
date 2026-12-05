import IMServerApplication
import IMServerContracts
import FluentKit
import IMActorContracts
import IMCore
import SQLKit
import Foundation

/// 在单个物理所有者数据库上执行已获准的房间读取。
/// 实时拉取在单条数据库快照中校验 activation 与成员可见性；
/// 其他查询沿用事务围栏。宿主缓存的就绪状态不是权限依据。
public struct ActorRoomQueryExecutor: Sendable {
    private let database: any Database
    private let timeouts: RoomActivationSQLTimeouts

    public init(database: any Database, timeouts: RoomActivationSQLTimeouts = .default) {
        self.database = database
        self.timeouts = timeouts
    }

    public func log(_ query: RoomLogQuery, token: RoomActivationToken) async throws -> RoomLogQueryResult {
        switch query {
        case .pull(let request): return try await pullSnapshot(request, token: token)
        case .subscribe(let request):
            return try await withFencedRead(roomIDs: [query.roomID], tokens: [token], source: .groupEventSubscribe) { transaction in
                let subscription = try await PostgresGroupEventLogStore(database: transaction)
                    .subscribe(roomID: request.roomID, actorUserID: request.actorUserID)
                return .subscription(try .init(subscription))
            }
        }
    }

    /// Pure authorized snapshot: does not serialize behind uncommitted room
    /// commands, but validates the full activation and viewer in PostgreSQL.
    public func pullSnapshot(_ request: ActorRoomLogPullWire, token: RoomActivationToken) async throws -> RoomLogQueryResult {
        guard request.roomID == token.roomID else { throw RoomActorStateError.activationChanged }
        let id = UUID()
        let item = GrantedRoomLogPull(id: id, token: token, query: request,
            callDeadline: RoomSQLDeadline.current ?? .now.advanced(by: .seconds(10)))
        let observed = (database as? EventLoopBalancedDatabase)?.usingObservationSource(.groupEventPull) ?? database
        let result = try await withOwnerBatchConnection(database: observed, deadline: item.callDeadline,
            metrics: nil, interrupted: { _ in }) { borrowed, _ in
            try await self.pullSubgroup([item], database: borrowed, maximumResponseBytes: 4_194_304)
        }
        guard let value = result.results[id] else { throw RoomRecoveryReadError.corruptPersistence }
        let response = try value.get()
        if case .failure(let reason) = response {
            switch reason {
            case .invalidRequest: throw GroupEventLogError.invalidRequest
            case .roomNotFound: throw GroupEventLogError.roomNotFound
            case .actorNotMember: throw GroupEventLogError.actorNotMember
            case .corruptPersistenceState: throw GroupEventLogError.corruptPersistenceState
            }
        }
        return response
    }

    /// Each subgroup finishes its statement snapshot before delivering its pages together. The physical loan
    /// and collector's actual slot remain owned across all sequential groups.
    package func pullSnapshots(_ items: [GrantedRoomLogPull], maximumResponseBytes: Int,
        onSettled: @escaping @Sendable ([UUID: Result<RoomLogQueryResult, any Error>]) async -> Void
    ) async throws {
        guard !items.isEmpty, items.count <= 100, Set(items.map(\.id)).count == items.count,
              maximumResponseBytes > 0 else { throw HostRoomRecoveryBatchError.corruptResult }
        let originalDeadline = items.map(\.callDeadline).min()!
        let deadline = RoomSQLDeadline.current.map { min($0, originalDeadline) } ?? originalDeadline
        let metrics = RoomSQLContinuationObservation.metrics
        let observed = (database as? EventLoopBalancedDatabase)?.usingObservationSource(.groupEventPull) ?? database
        // Capture the absolute deadline and recorder before NIO creates a task;
        // future.get cancellation never releases the real connection early.
        try await withOwnerBatchConnection(database: observed, deadline: deadline,
            metrics: nil, interrupted: { _ in }) { borrowed, isUsable in
            try await RoomSQLDeadline.withSelectedDeadline(deadline) {
                try await RoomSQLContinuationObservation.$metrics.withValue(metrics) {
                    var remaining = items
                    // Fixed scalar packing hints only: no authority, cursor
                    // result, event IDs or payloads survive a statement.
                    var byteHints: [UUID: Int] = [:]
                    while !remaining.isEmpty {
                        guard ContinuousClock.now < deadline, isUsable() else { throw HostRoomRecoveryBatchError.deadlineExceeded }
                        let selected = try Self.selectPullInputs(remaining, byteHints: byteHints,
                            maximumResponseBytes: maximumResponseBytes)
                        let batch = try await self.pullSubgroup(selected, database: borrowed,
                            maximumResponseBytes: maximumResponseBytes)
                        byteHints.merge(batch.byteHints) { _, fresh in fresh }
                        let completed = Set(batch.results.keys)
                        guard !completed.isEmpty, completed.isSubset(of: Set(remaining.map(\.id))) else {
                            throw HostRoomRecoveryBatchError.corruptResult
                        }
                        // Publish completed pages before executing the next SQL subgroup.
                        var outcomes = batch.results
                        for item in remaining {
                            if item.callDeadline <= .now, case .success? = outcomes[item.id] {
                                outcomes[item.id] = .failure(HostRoomRecoveryBatchError.deadlineExceeded)
                            }
                        }
                        await onSettled(outcomes)
                        remaining.removeAll { completed.contains($0.id) }
                        for id in completed { byteHints.removeValue(forKey: id) }
                    }
                }
            }
        }
    }

    private struct PullSubgroup: Sendable {
        let results: [UUID: Result<RoomLogQueryResult, any Error>]
        var byteHints: [UUID: Int] = [:]
    }

    private static func selectPullInputs(_ remaining: [GrantedRoomLogPull],
        byteHints: [UUID: Int], maximumResponseBytes: Int
    ) throws -> [GrantedRoomLogPull] {
        // A retired token and its successor never share one authority result.
        var tokens: [RoomID: RoomActivationToken] = [:]
        let coherent = remaining.filter { item in
            if let selected = tokens[item.token.roomID] { return selected == item.token }
            tokens[item.token.roomID] = item.token
            return true
        }
        let unknown = coherent.filter { byteHints[$0.id] == nil }
        // Initial discovery computes pages and bounds in one statement. Later
        // subgroups use only scalar size hints; authority is always re-read.
        if !unknown.isEmpty { return unknown }
        var selected: [GrantedRoomLogPull] = [], bytes = 2
        for item in coherent {
            guard let upper = byteHints[item.id], upper >= 0 else { throw HostRoomRecoveryBatchError.corruptResult }
            let additional = upper.addingReportingOverflow(1)
            let next = bytes.addingReportingOverflow(additional.partialValue)
            guard !additional.overflow, !next.overflow else { throw HostRoomRecoveryBatchError.corruptResult }
            if next.partialValue <= maximumResponseBytes {
                selected.append(item); bytes = next.partialValue
            } else if selected.isEmpty {
                // A conservative singleton estimate is not a public rejection.
                return [item]
            }
        }
        guard !selected.isEmpty else { throw HostRoomRecoveryBatchError.corruptResult }
        return selected
    }

    private func pullSubgroup(_ items: [GrantedRoomLogPull], database: any Database,
        maximumResponseBytes: Int
    ) async throws -> PullSubgroup {
        if timeouts != .default {
            return try await withRoomScopedTransaction(database: database, timeouts: timeouts) { scoped in
                try await self.pullSubgroupSnapshot(items, database: scoped, maximumResponseBytes: maximumResponseBytes)
            }
        }
        return try await pullSubgroupSnapshot(items, database: database, maximumResponseBytes: maximumResponseBytes)
    }

    private func pullSubgroupSnapshot(_ items: [GrantedRoomLogPull], database: any Database,
        maximumResponseBytes: Int
    ) async throws -> PullSubgroup {
        guard let sql = database as? any SQLDatabase else { throw RoomRecoveryReadError.corruptPersistence }
        (database as? any ObservedDatabaseHandle)?.loanObservation?.setSQLPhase(.readBody)
        var tokens: [RoomID: RoomActivationToken] = [:]
        var results: [UUID: Result<RoomLogQueryResult, any Error>] = [:], input: [GroupEventPullBatchInput] = []
        for (ordinal, item) in items.enumerated() {
            guard item.query.roomID == item.token.roomID,
                  tokens[item.token.roomID].map({ $0 == item.token }) ?? true else {
                throw RoomActorStateError.activationChanged
            }
            tokens[item.token.roomID] = item.token
            do { input.append(try .init(ordinal: ordinal, query: item.query)) }
            catch let error as GroupEventLogError { results[item.id] = .success(.failure(.init(error))) }
        }
        guard !input.isEmpty else { return PullSubgroup(results: results) }
        let packed = try await packedGroupEventPulls(input, tokens: tokens,
            maximumBytes: maximumResponseBytes, sql: sql)
        var hints: [UUID: Int] = [:]
        for value in input {
            let item = items[value.ordinal]
            hints[item.id] = packed.byteHints[value.ordinal]
            guard packed.selected.contains(value.ordinal) else { continue }
            if let error = packed.failures[value.ordinal] { results[item.id] = .failure(error); continue }
            guard let facts = packed.metadata[value.ordinal] else { throw RoomRecoveryReadError.corruptPersistence }
            do {
                try facts.validate()
                let page = try decodeGroupEventPull(packed.rows[value.ordinal] ?? [],
                    roomID: item.query.roomID, afterRoomSequence: item.query.afterRoomSequence)
                guard page.events.count == Int(facts.eventCount),
                      page.nextRoomSequence == max(item.query.afterRoomSequence, UInt64(facts.scannedThrough!)),
                      page.hasMore == facts.hasMore!,
                      page.logTrimmedThroughRoomSequence == UInt64(facts.trimmedThrough!) else {
                    throw GroupEventLogError.corruptPersistenceState
                }
                let wire = try ActorRoomLogPageWire(page)
                guard try wire.protobufResponseByteCount() + 64 <= hints[item.id]! else {
                    throw GroupEventLogError.corruptPersistenceState
                }
                results[item.id] = .success(.page(wire))
            } catch let error as GroupEventLogError { results[item.id] = .success(.failure(.init(error))) }
        }
        if results.isEmpty, let value = input.first {
            let item = items[value.ordinal]
            if let failure = packed.failures[value.ordinal] { results[item.id] = .failure(failure) }
            else {
                // A conservative batching bound cannot reject a legal native
                // singleton page. Repeat with its independent scalar budget.
                let scalar = try await pullSubgroupSnapshot([item], database: database, maximumResponseBytes: Int.max / 4)
                return .init(results: scalar.results, byteHints: hints)
            }
        }
        return .init(results: results, byteHints: hints)
    }

    public func directory(_ query: RoomDirectoryQuery, token: RoomActivationToken) async throws -> RoomDirectoryResult {
        try await withFencedRead(roomIDs: [query.roomID], tokens: [token]) { transaction in
            switch query {
            case .membership(let wire):
                do {
                    let page = try await PostgresRoomMembershipDirectoryStore(database: transaction)
                        .list(wire.domainValue())
                    return .membership(.init(page))
                } catch let error as RoomMembershipDirectoryError {
                    return .membershipFailure(.init(error))
                }
            case .roleBaseline(let wire):
                do {
                    let baseline = try await PostgresGroupRolePolicyBaselineStore(database: transaction)
                        .readRolePolicyBaseline(roomID: wire.roomID, actorUserID: wire.actorUserID)
                    return .roleBaseline(.init(baseline))
                } catch let error as GroupRolePolicyBaselineError {
                    return .roleBaselineFailure(.init(error))
                }
            }
        }
    }

    /// `tokens` 必须与查询的精确房间集合一致。
    /// 随后既有恢复存储只执行一条集合 SQL 语句，而非每房间一次调用。
    public func recovery(_ query: RoomRecoveryQuery, tokens: [RoomActivationToken]) async throws -> RoomRecoveryResult {
        try await withFencedRead(roomIDs: query.roomIDs, tokens: tokens, source: .roomRecovery) { transaction in
            do {
                switch query {
                case .states(let wire):
                    let values = try await PostgresRoomRecoveryStore(database: transaction)
                        .states(roomIDs: wire.roomIDs, actorUserID: wire.actorUserID)
                    return .states(try .init(values, requestedRoomIDs: wire.roomIDs))
                case .latestVisible(let wire):
                    let values = try await PostgresRoomLatestVisibleStore(database: transaction)
                        .latestVisible(roomIDs: wire.roomIDs, actorUserID: wire.actorUserID)
                    return .latestVisible(try .init(values, requestedRoomIDs: wire.roomIDs))
                }
            } catch let error as RoomRecoveryReadError {
                return .failure(.init(error))
            }
        }
    }

    /// Only Host-admitted turns reach this physical-owner collection point.
    /// No viewer result is keyed by room alone, and no in-flight SQL is split
    /// into per-room retries after an infrastructure failure.
    public func recoveryStates(_ turns: [GrantedRoomReadTurn], schema: String = "im") async throws
        -> [RoomStateReadKey: Result<RoomStateReadResult, any Error>] {
        guard !turns.isEmpty, turns.count <= 100 else { throw RoomRecoveryReadError.invalidRequest }
        var tokens: [RoomID: RoomActivationToken] = [:]
        var keys: [RoomStateReadKey] = []
        var seen: Set<RoomStateReadKey> = []
        for turn in turns {
            if let old = tokens[turn.token.roomID], old != turn.token { throw RoomActorStateError.activationChanged }
            tokens[turn.token.roomID] = turn.token
            let key = RoomStateReadKey(roomID: turn.token.roomID, viewerUserID: turn.actorUserID)
            if seen.insert(key).inserted { keys.append(key) }
        }
        let selectedKeys = keys, selectedTokens = Array(tokens.values)
        let observed = (database as? EventLoopBalancedDatabase)?.usingObservationSource(.roomRecovery) ?? database
        let attempt = RoomTransactionAttempt()
        return try await withRoomScopedTransaction(database: observed, timeouts: timeouts) { transaction in
            try await attempt.body {
                guard let sql = transaction as? any SQLDatabase else { throw RoomRecoveryReadError.corruptPersistence }
                let observation = (transaction as? any ObservedDatabaseHandle)?.loanObservation
                observation?.setSQLPhase(.fence)
                let fenced = try await roomSnapshotReadActivationFences(tokens: selectedTokens, sql: sql,
                    schema: schema, timeouts: timeouts)
                var result: [RoomStateReadKey: Result<RoomStateReadResult, any Error>] = [:]
                var healthy: [RoomStateReadKey] = []
                for key in selectedKeys {
                    guard let outcome = fenced[key.roomID] else { throw RoomRecoveryReadError.corruptPersistence }
                    switch outcome {
                    case .success: healthy.append(key)
                    case .failure(let error): result[key] = .failure(error)
                    }
                }
                if !healthy.isEmpty {
                    observation?.setSQLPhase(.readBody)
                    let values = try await PostgresRoomRecoveryStore(database: transaction, schema: schema).states(keys: healthy)
                    for key in healthy {
                        guard let value = values[key] else { throw RoomRecoveryReadError.corruptPersistence }
                        result[key] = .success(value)
                    }
                }
                guard result.count == selectedKeys.count else { throw RoomRecoveryReadError.corruptPersistence }
                return result
            }
        }
    }

    func withFencedRead<Value: Sendable>(
        roomIDs: [RoomID], tokens: [RoomActivationToken], source: DatabaseLoanSource = .query,
        _ operation: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        guard !roomIDs.isEmpty, roomIDs.count <= 100,
              roomIDs.count == tokens.count,
              Set(roomIDs).count == roomIDs.count,
              Set(tokens.map(\.roomID)) == Set(roomIDs) else {
            throw RoomActorStateError.activationChanged
        }
        let attempt = RoomTransactionAttempt()
        do {
            let observed = (database as? EventLoopBalancedDatabase)?.usingObservationSource(source) ?? database
            return try await withRoomScopedTransaction(database: observed, timeouts: timeouts) { transaction in
                try await attempt.body {
                    guard let sql = transaction as? any SQLDatabase else {
                        throw RoomRecoveryReadError.corruptPersistence
                    }
                    let observation = (transaction as? any ObservedDatabaseHandle)?.loanObservation
                    observation?.setSQLPhase(.fence)
                    try await requireRoomActivations(tokens: tokens, sql: sql, timeouts: timeouts)
                    observation?.setSQLPhase(.readBody)
                    return try await operation(transaction)
                }
            }
        } catch {
            throw error
        }
    }
}
