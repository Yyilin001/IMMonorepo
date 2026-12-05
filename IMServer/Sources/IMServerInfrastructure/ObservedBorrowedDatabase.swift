import IMServerContracts
import FluentKit
import Logging
import NIOCore
import PostgresNIO
import SQLKit

protocol RoomSQLSessionDefaults {
    var roomSQLSessionTimeouts: RoomActivationSQLTimeouts? { get }
}

protocol ObservedDatabaseHandle {
    var loanObservation: DatabaseLoanObservation? { get }
}

/// Observes an already borrowed handle. Nested operations keep this same loan;
/// no extra connection, transaction, SQL or task is introduced.
func observeBorrowedDatabase(_ database: any Database,
    observation: DatabaseLoanObservation?,
    sessionTimeouts: RoomActivationSQLTimeouts? = nil) -> any Database {
    let sessionTimeouts = sessionTimeouts ?? (database as? any RoomSQLSessionDefaults)?.roomSQLSessionTimeouts
    // Re-entering the same loan must not build another observation wrapper.
    if let existing = database as? any ObservedDatabaseHandle,
       existing.loanObservation === observation,
       (database as? any RoomSQLSessionDefaults)?.roomSQLSessionTimeouts == sessionTimeouts {
        return database
    }
    guard observation != nil || sessionTimeouts != nil, let sql = database as? any SQLDatabase else { return database }
    let core = ObservedSQLBorrow(database: database, sql: sql, observation: observation, roomSQLSessionTimeouts: sessionTimeouts)
    if let postgres = database as? any PostgresDatabase,
       let control = database as? any TransactionControlDatabase {
        return ObservedPostgresBorrow(core: core, postgres: postgres, control: control)
    }
    return core
}

private struct ObservedSQLBorrow: Database, SQLDatabase, ObservedDatabaseHandle, RoomSQLSessionDefaults {
    let database: any Database
    let sql: any SQLDatabase
    let observation: DatabaseLoanObservation?
    let roomSQLSessionTimeouts: RoomActivationSQLTimeouts?
    var loanObservation: DatabaseLoanObservation? { observation }
    var context: DatabaseContext { database.context }
    var inTransaction: Bool { database.inTransaction }
    var logger: Logger { sql.logger }
    var eventLoop: any EventLoop { database.eventLoop }
    var dialect: any SQLDialect { sql.dialect }
    var queryLogLevel: Logger.Level? { sql.queryLogLevel }
    var version: (any SQLDatabaseReportedVersion)? { sql.version }

    func observe(phase: DatabaseLoanSQLPhase? = nil,
        _ operation: () -> EventLoopFuture<Void>) -> EventLoopFuture<Void> {
        guard let observation else { return operation() }
        let token = observation.startSQL(phase: phase)
        let actual = operation()
        actual.whenComplete { [observation] _ in observation.finishSQL(token) }
        return actual
    }
    func execute(query: DatabaseQuery,
        onOutput: @escaping @Sendable (any DatabaseOutput) -> Void) -> EventLoopFuture<Void> {
        observe { database.execute(query: query, onOutput: onOutput) }
    }
    func execute(schema: DatabaseSchema) -> EventLoopFuture<Void> {
        observe { database.execute(schema: schema) }
    }
    func execute(enum value: DatabaseEnum) -> EventLoopFuture<Void> {
        observe { database.execute(enum: value) }
    }
    func execute(sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> Void) -> EventLoopFuture<Void> {
        observe { sql.execute(sql: query, onRow) }
    }
    func execute(sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> Void) async throws {
        // Track actual SDK completion, rather than the lifetime of a waiter.
        let actual: EventLoopFuture<Void> = execute(sql: query, onRow)
        try await actual.get()
    }
    func transaction<T>(_ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        database.transaction { [observation, roomSQLSessionTimeouts] borrowed in
            closure(observeBorrowedDatabase(borrowed, observation: observation, sessionTimeouts: roomSQLSessionTimeouts))
        }
    }
    func withConnection<T>(_ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        database.withConnection { [observation, roomSQLSessionTimeouts] borrowed in
            closure(observeBorrowedDatabase(borrowed, observation: observation, sessionTimeouts: roomSQLSessionTimeouts))
        }
    }
    func withSession<R>(_ closure: @escaping @Sendable (any SQLDatabase) async throws -> R) async throws -> R {
        try await sql.withSession { [observation, database, roomSQLSessionTimeouts] session in
            try await closure(ObservedSQLBorrow(database: database, sql: session, observation: observation, roomSQLSessionTimeouts: roomSQLSessionTimeouts))
        }
    }
}

/// Preserve the driver's conditional transaction/physical-connection capability.
/// Explicit BEGIN/COMMIT/ROLLBACK also belong to the same actual loan.
private struct ObservedPostgresBorrow: Database, SQLDatabase, PostgresDatabase, TransactionControlDatabase, ObservedDatabaseHandle, RoomSQLSessionDefaults {
    let core: ObservedSQLBorrow
    let postgres: any PostgresDatabase
    let control: any TransactionControlDatabase
    var loanObservation: DatabaseLoanObservation? { core.observation }
    var roomSQLSessionTimeouts: RoomActivationSQLTimeouts? { core.roomSQLSessionTimeouts }
    var context: DatabaseContext { core.context }
    var inTransaction: Bool { core.inTransaction }
    var logger: Logger { core.logger }
    var eventLoop: any EventLoop { core.eventLoop }
    var dialect: any SQLDialect { core.dialect }
    var queryLogLevel: Logger.Level? { core.queryLogLevel }
    var version: (any SQLDatabaseReportedVersion)? { core.version }
    func execute(query: DatabaseQuery,
        onOutput: @escaping @Sendable (any DatabaseOutput) -> Void) -> EventLoopFuture<Void> {
        core.execute(query: query, onOutput: onOutput)
    }
    func execute(schema: DatabaseSchema) -> EventLoopFuture<Void> { core.execute(schema: schema) }
    func execute(enum value: DatabaseEnum) -> EventLoopFuture<Void> { core.execute(enum: value) }
    func execute(sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> Void) -> EventLoopFuture<Void> {
        core.execute(sql: query, onRow)
    }
    func execute(sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> Void) async throws {
        try await core.execute(sql: query, onRow)
    }
    func transaction<T>(_ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        core.transaction(closure)
    }
    func withConnection<T>(_ closure: @escaping @Sendable (any Database) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        core.withConnection(closure)
    }
    func withSession<R>(_ closure: @escaping @Sendable (any SQLDatabase) async throws -> R) async throws -> R {
        try await core.withSession(closure)
    }
    func beginTransaction() -> EventLoopFuture<Void> { core.observe(phase: .transactionControl) { control.beginTransaction() } }
    func commitTransaction() -> EventLoopFuture<Void> { core.observe(phase: .transactionControl) { control.commitTransaction() } }
    func rollbackTransaction() -> EventLoopFuture<Void> { core.observe(phase: .transactionControl) { control.rollbackTransaction() } }
    func send(_ request: any PostgresRequest, logger: Logger) -> EventLoopFuture<Void> {
        core.observe { postgres.send(request, logger: logger) }
    }
    func withConnection<T>(_ closure: @escaping (PostgresConnection) -> EventLoopFuture<T>) -> EventLoopFuture<T> {
        postgres.withConnection(closure)
    }
}
