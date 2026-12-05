import FluentPostgresDriver
import Foundation
import IMServer
import IMServerInfrastructure
import SQLKit
import Testing

@Suite("EventLoop database pool")
struct EventLoopDatabasePoolTests {
    @Test("one retained database handle is materialized per distinct EventLoop")
    func materializesEveryEventLoop() async throws {
        let resources = makeDatabaseTestResources(eventLoopThreads: 2)
        do {
            resources.databases.use(
                try .postgres(url: "postgres://im:unused@127.0.0.1:1/im", maxConnectionsPerEventLoop: 1),
                as: .psql,
                isDefault: true
            )
            let pool = try EventLoopDatabasePool(
                databases: resources.databases,
                logger: resources.logger,
                identifier: .psql,
                eventLoops: Array(resources.eventLoopGroup.makeIterator())
            )
            #expect(pool.database.configuredEventLoopCount == 2)
            #expect(Set(pool.eventLoopDatabases.map { ObjectIdentifier($0.eventLoop) }).count == 2)
            try await resources.shutdown()
        } catch {
            try? await resources.shutdown()
            throw error
        }
    }

    @Test("empty and duplicate EventLoop topologies fail before startup")
    func rejectsInvalidTopology() async throws {
        let resources = makeDatabaseTestResources()
        do {
            let eventLoop = resources.eventLoopGroup.next()
            #expect(throws: EventLoopDatabasePoolError.emptyEventLoopSet) {
                _ = try EventLoopDatabasePool(databases: resources.databases, logger: resources.logger,
                                                identifier: .psql, eventLoops: [])
            }
            #expect(throws: EventLoopDatabasePoolError.duplicateEventLoop) {
                _ = try EventLoopDatabasePool(databases: resources.databases, logger: resources.logger,
                                                identifier: .psql, eventLoops: [eventLoop, eventLoop])
            }
            #expect(throws: EventLoopDatabasePoolError.databaseNotRegistered) {
                _ = try EventLoopDatabasePool(databases: resources.databases, logger: resources.logger,
                                                identifier: .psql, eventLoops: [eventLoop])
            }
            try await resources.shutdown()
        } catch {
            try? await resources.shutdown()
            throw error
        }
    }

    @Test("real queries, transactions and sessions retain their selected PostgreSQL backend")
    func realQueriesUseEveryEventLoopPool() async throws {
        guard let databaseURL = ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_URL"],
              ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"
        else { return }
        let resources = makeDatabaseTestResources(eventLoopThreads: 2)
        do {
            resources.databases.use(try .postgres(url: databaseURL, maxConnectionsPerEventLoop: 1),
                                    as: .psql, isDefault: true)
            let pool = try EventLoopDatabasePool(
                databases: resources.databases,
                logger: resources.logger,
                identifier: .psql,
                eventLoops: Array(resources.eventLoopGroup.makeIterator())
            )
            var backendPIDs = Set<Int>()
            for _ in 0..<2 {
                let row = try #require(try await pool.database.raw("SELECT pg_backend_pid() AS value")
                    .first(decoding: BackendPIDRow.self))
                backendPIDs.insert(row.value)
            }
            #expect(backendPIDs.count == 2)

            var transactionalBackendPIDs = Set<Int>()
            for _ in 0..<2 {
                let pid = try await pool.database.transaction { transaction in
                    let sql = try #require(transaction as? any SQLDatabase)
                    let first = try #require(try await sql.raw("SELECT pg_backend_pid() AS value")
                        .first(decoding: BackendPIDRow.self)).value
                    let second = try #require(try await sql.raw("SELECT pg_backend_pid() AS value")
                        .first(decoding: BackendPIDRow.self)).value
                    #expect(first == second)
                    return first
                }
                transactionalBackendPIDs.insert(pid)
            }
            #expect(transactionalBackendPIDs.count == 2)

            var sessionBackendPIDs = Set<Int>()
            for _ in 0..<2 {
                let pid = try await pool.database.withSession { sql in
                    let first = try #require(try await sql.raw("SELECT pg_backend_pid() AS value")
                        .first(decoding: BackendPIDRow.self)).value
                    let second = try #require(try await sql.raw("SELECT pg_backend_pid() AS value")
                        .first(decoding: BackendPIDRow.self)).value
                    #expect(first == second)
                    return first
                }
                sessionBackendPIDs.insert(pid)
            }
            #expect(sessionBackendPIDs.count == 2)
            try await resources.shutdown()
        } catch {
            try? await resources.shutdown()
            throw error
        }
    }
}

private struct BackendPIDRow: Decodable { let value: Int }
