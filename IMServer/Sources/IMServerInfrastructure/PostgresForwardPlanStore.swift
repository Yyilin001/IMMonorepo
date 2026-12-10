import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

extension ForwardPlanService {
    public init(
        store: PostgresForwardPlanStore,
        port: OwnerAwareForwardPlanPort,
        wakeSignal: ForwardPlanWakeSignal? = nil,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.init(store: store as any ForwardPlanStoring, port: port, wakeSignal: wakeSignal, clock: clock)
    }

    public init(
        store: PostgresForwardPlanStore,
        reconcile: @escaping @Sendable (UserID, ForwardMessagesCommand, Bool) async throws -> [ForwardPlanItemResult]?,
        wakeSignal: ForwardPlanWakeSignal? = nil,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.init(store: store as any ForwardPlanStoring, reconcile: reconcile, wakeSignal: wakeSignal, clock: clock)
    }
}

/// Account metadata only. Room content and acceptance remain owned by RoomRef.
/// A processing child is a durable handoff; recovery never turns it into an unstarted cancellation.
public struct PostgresForwardPlanStore: ForwardPlanStoring, Sendable {
    private let database: any Database
    private let clock: @Sendable () -> Date
    public init(database: any Database, clock: @escaping @Sendable () -> Date = Date.init) {
        self.database = database; self.clock = clock
    }
    public func dueCommands(limit:Int=16) async throws -> [ForwardPlanOperationCommand] {
        guard (1...64).contains(limit) else { throw ForwardPlanValidationError.invalidPlan }
        let rows = try await withBoundedPostgresStatement(database: database, deadline: .now + .seconds(10)) { sql in
            try await sql.raw("SELECT command_json::text AS command_json FROM im.forward_plan_operations WHERE resolved_json IS NULL AND next_action_at<=\(bind:clock()) ORDER BY next_action_at,actor_user_id,operation_id LIMIT \(bind:limit)").all(decoding: CommandRow.self)
        }
        return try rows.map { try ServerJSON.decode(ForwardPlanOperationCommand.self,from:Data($0.command_json.utf8)) }
    }
    public func deferNextAction(_ command:ForwardPlanOperationCommand) async throws {
        try await withBoundedPostgresStatement(database: database, deadline: .now + .seconds(10)) { sql in
            try await sql.raw("UPDATE im.forward_plan_operations SET next_action_at=\(bind:clock().addingTimeInterval(2)) WHERE actor_user_id=\(bind:try command.actorUserID.requireUUID()) AND operation_id=\(bind:try command.operationID.requireUUID()) AND resolved_json IS NULL").run()
        }
    }
    private struct CommandRow:Decodable { let command_json:String }
    public func submit(_ command: ForwardPlanOperationCommand) async throws -> ForwardPlanRecoveryResult {
        try await locked(command) { [self] sql, existing in
            if let existing { return try result(existing, command: command) }
            let now = try milliseconds(clock())
            let expired = command.firstSubmissionDeadlineMilliseconds <= now || command.firstSubmissionDeadlineMilliseconds - now > 86_400_000
            let progress = try initial(command, cancelled: expired, now: now)
            let resolved = expired ? try terminal(command, progress: progress, outcome: .rejected(.expiredUnsubmitted), now: now) : nil
            try await insert(command, progress: progress, resolved: resolved, sql: sql)
            return resolved.map(ForwardPlanRecoveryResult.receipt) ?? .processing(progress)
        }
    }
    public func recover(_ request: ForwardPlanRecoveryRequest) async throws -> ForwardPlanRecoveryResult {
        let command = request.command
        return try await locked(command) { [self] sql, existing in
            let now = try milliseconds(clock())
            guard let existing else {
                guard request.action != .query else { return .unresolved }
                let progress = try initial(command, cancelled: true, now: now)
                let resolved = try terminal(command, progress: progress, outcome: .closedBeforeStart, now: now)
                try await insert(command, progress: progress, resolved: resolved, sql: sql)
                return .receipt(resolved)
            }
            let prior = try result(existing, command: command)
            guard case .processing(let progress) = prior, request.action != .query else { return prior }
            let started = progress.children.contains { if case .pending = $0.state { return false }; return true }
            guard request.action == .cancelRemaining || !started else { return prior }
            let children = try progress.children.map { child in
                guard case .pending = child.state else { return child }
                return try cancelledChild(command, index: child.index, now: now)
            }
            let allResolved = children.allSatisfy { if case .resolved = $0.state { return true }; return false }
            let next = try ForwardPlanProgress(identity: command.identity, fingerprint: command.fingerprint,
                executionState: allResolved ? .completed : .cancelling, children: children)
            let resolved = allResolved ? try terminal(command, progress: next,
                outcome: started ? .completed(.derive(command: command, progress: next)) : .closedBeforeStart, now: now) : nil
            try await update(command, progress: next, resolved: resolved, sql: sql)
            return resolved.map(ForwardPlanRecoveryResult.receipt) ?? .processing(next)
        }
    }
    /// The returned frozen child is the only execution payload. Claim and cancellation share the parent lock.
    public func claimNext(_ command: ForwardPlanOperationCommand) async throws -> ForwardMessagesCommand? {
        try await locked(command) { [self] sql, existing in
            guard let existing, case .processing(let progress) = try result(existing, command: command),
                  progress.executionState != .cancelling else { return nil }
            if progress.executionState == .waitingToStart,
               command.firstSubmissionDeadlineMilliseconds <= (try milliseconds(clock())) {
                let now = try milliseconds(clock())
                let expired = try initial(command, cancelled: true, now: now)
                let resolved = try terminal(command, progress: expired, outcome: .rejected(.expiredUnsubmitted), now: now)
                try await update(command, progress: expired, resolved: resolved, sql: sql)
                return nil
            }
            if let existing=progress.children.first(where:{if case .processing=$0.state { return true };return false}) {
                return try command.childCommand(index:existing.index)
            }
            guard let child = progress.children.first(where: { if case .pending = $0.state { return true }; return false }) else { return nil }
            let children = try progress.children.map { value in
                value.index == child.index ? try ForwardPlanChildProgress(index: value.index, operationID: value.operationID, state: .processing) : value
            }
            let next = try ForwardPlanProgress(identity: command.identity, fingerprint: command.fingerprint, executionState: .processing, children: children)
            try await update(command, progress: next, resolved: nil, sql: sql)
            return try command.childCommand(index: child.index)
        }
    }
    /// Call only with a receipt obtained from the child owner authority, never current visibility failures.
    public func record(_ child: ForwardPlanChildReceipt, command: ForwardPlanOperationCommand) async throws -> ForwardPlanRecoveryResult {
        guard child.validates(command: command), case .completed = child.outcome else { throw ForwardPlanValidationError.invalidReceipt }
        return try await locked(command) { [self] sql, existing in
            guard let existing else { throw ForwardPlanValidationError.invalidProgress }
            let prior = try result(existing, command: command)
            guard case .processing(let progress) = prior else { return prior }
            if case .resolved(let old) = progress.children[Int(child.index)].state {
                guard old.outcome == child.outcome else { throw ForwardPlanValidationError.invalidReceipt }; return prior
            }
            guard case .processing = progress.children[Int(child.index)].state else { throw ForwardPlanValidationError.invalidProgress }
            let children = try progress.children.map { value in value.index == child.index ? try .init(index: value.index, operationID: value.operationID, state: .resolved(child)) : value }
            let complete = children.allSatisfy { if case .resolved = $0.state { return true }; return false }
            let next = try ForwardPlanProgress(identity: command.identity, fingerprint: command.fingerprint, executionState: complete ? .completed : progress.executionState, children: children)
            guard next.canAdvance(from: progress, command: command) else { throw ForwardPlanValidationError.invalidProgress }
            let resolved = complete ? try terminal(command, progress: next, outcome: .completed(.derive(command: command, progress: next)), now: milliseconds(clock())) : nil
            try await update(command, progress: next, resolved: resolved, sql: sql)
            return resolved.map(ForwardPlanRecoveryResult.receipt) ?? .processing(next)
        }
    }
    private func locked<T: Sendable>(_ command: ForwardPlanOperationCommand,
        operation: @escaping @Sendable (any SQLDatabase, Row?) async throws -> T) async throws -> T {
        try await withRoomActivationTransaction(database: database, deadline: .now + .seconds(10)) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ForwardPlanValidationError.invalidProgress }
            let identity = try command.identity
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "forward-plan:" + identity.storageKey),0))").run()
            let row = try await sql.raw("SELECT command_json::text,progress_json::text,resolved_json::text FROM im.forward_plan_operations WHERE actor_user_id=\(bind: try command.actorUserID.requireUUID()) AND operation_id=\(bind: try command.operationID.requireUUID()) FOR UPDATE").first(decoding: Row.self)
            return try await operation(sql, row)
        }
    }
    private struct Row: Decodable, Sendable {
        let command_json: String; let progress_json: String; let resolved_json: String?
    }
    private func result(_ row: Row, command: ForwardPlanOperationCommand) throws -> ForwardPlanRecoveryResult {
        let saved = try ServerJSON.decode(ForwardPlanOperationCommand.self, from: Data(row.command_json.utf8))
        guard try saved.fingerprint == command.fingerprint, try saved.identity == command.identity else { return .fingerprintConflict }
        if let json = row.resolved_json {
            let resolved = try ServerJSON.decode(ForwardPlanResolvedResult.self, from: Data(json.utf8))
            guard resolved.validates(command: command) else { throw ForwardPlanValidationError.invalidReceipt }; return .receipt(resolved)
        }
        let progress = try ServerJSON.decode(ForwardPlanProgress.self, from: Data(row.progress_json.utf8))
        guard progress.validates(command: command) else { throw ForwardPlanValidationError.invalidProgress }; return .processing(progress)
    }
    private func initial(_ command: ForwardPlanOperationCommand, cancelled: Bool, now: UInt64) throws -> ForwardPlanProgress {
        let children = try (0..<command.childCount).map { index in
            cancelled ? try cancelledChild(command, index: index, now: now) : try .init(index: index, operationID: command.childCommand(index: index).operationID, state: .pending)
        }
        return try .init(identity: command.identity, fingerprint: command.fingerprint, executionState: cancelled ? .completed : .waitingToStart, children: children)
    }
    private func cancelledChild(_ command: ForwardPlanOperationCommand, index: UInt64, now: UInt64) throws -> ForwardPlanChildProgress {
        let child = try ForwardPlanChildReceipt(parentIdentity: command.identity, parentFingerprint: command.fingerprint, index: index, operationID: command.childCommand(index: index).operationID, outcome: .cancelledBeforeStart, resolvedAtMilliseconds: now)
        return try .init(index: index, operationID: child.operationID, state: .resolved(child))
    }
    private func terminal(_ command: ForwardPlanOperationCommand, progress: ForwardPlanProgress, outcome: ForwardPlanTerminalOutcome, now: UInt64) throws -> ForwardPlanResolvedResult {
        try .init(receipt: .init(identity: command.identity, fingerprint: command.fingerprint, outcome: outcome, resolvedAtMilliseconds: now), progress: progress)
    }
    private func insert(_ command: ForwardPlanOperationCommand, progress: ForwardPlanProgress, resolved: ForwardPlanResolvedResult?, sql: any SQLDatabase) async throws {
        if resolved == nil {
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "forward-plan-admission:" + command.actorUserID.rawValue),0))").run()
            guard let count = try await sql.raw("SELECT count(*)::bigint AS count FROM im.forward_plan_operations WHERE actor_user_id=\(bind: try command.actorUserID.requireUUID()) AND resolved_json IS NULL").first(decoding: Count.self), count.count < 64 else {
                throw ForwardPlanStoreError.admissionUnavailable
            }
        }
        try await sql.raw("INSERT INTO im.forward_plan_operations(next_action_at,actor_user_id,operation_id,command_json,progress_json,resolved_json) VALUES(\(bind: clock()),\(bind: try command.actorUserID.requireUUID()),\(bind: try command.operationID.requireUUID()),\(bind: json(command))::jsonb,\(bind: json(progress))::jsonb,\(bind: resolved.map { try json($0) })::jsonb)").run()
    }
    private struct Count: Decodable { let count: Int64 }
    private func update(_ command: ForwardPlanOperationCommand, progress: ForwardPlanProgress, resolved: ForwardPlanResolvedResult?, sql: any SQLDatabase) async throws {
        try await sql.raw("UPDATE im.forward_plan_operations SET progress_json=\(bind: json(progress))::jsonb,resolved_json=\(bind: resolved.map { try json($0) })::jsonb WHERE actor_user_id=\(bind: try command.actorUserID.requireUUID()) AND operation_id=\(bind: try command.operationID.requireUUID()) AND resolved_json IS NULL").run()
    }
    private func json<T: Encodable>(_ value: T) throws -> String { String(decoding: try ServerJSON.encode(value), as: UTF8.self) }
    private func milliseconds(_ value: Date) throws -> UInt64 {
        let ms = value.timeIntervalSince1970 * 1000
        guard ms.isFinite, ms > 0, ms < Double(Int64.max) else { throw ForwardPlanValidationError.invalidReceipt }
        return UInt64(ms)
    }
}
