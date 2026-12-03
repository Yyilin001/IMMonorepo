import Foundation
import IMV2ActorContracts
import IMV2ServerContracts
import IMV2ServerInfrastructure
import Logging
import NIOPosix
import PostgresKit
import PostgresNIO
import Testing
@testable import IMV2ServerApp

struct GatewaySingleRoomCoreAuthorityTests {
    @Test("Room Core rejects a competing writer and fences a retained incarnation",
          .timeLimit(.minutes(1)),
          .enabled(if: ProcessInfo.processInfo.environment["IMV2_ROOM_CORE_AUTHORITY_TEST_DATABASE_URL"] != nil))
    func exclusiveWriterOnPostgres() async throws {
        let url = try #require(ProcessInfo.processInfo.environment["IMV2_ROOM_CORE_AUTHORITY_TEST_DATABASE_URL"])
        let policy = try V2PostgresRuntimePolicy(environment: AuthorityTestEnvironment(values: [
            "IM_V2_DATABASE_EVENT_LOOP_THREADS": "1",
            "IM_V2_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP": "4",
            "IM_V2_DATABASE_MAX_TOTAL_CONNECTIONS": "4",
            "IM_V2_MAX_USER_SHARD_STORES": "1",
            "IM_V2_DATABASE_CONNECT_TIMEOUT_MS": "2000",
            "IM_V2_DATABASE_POOL_TIMEOUT_MS": "1000",
            "IM_V2_DATABASE_STATEMENT_TIMEOUT_MS": "2000",
            "IM_V2_DATABASE_LOCK_TIMEOUT_MS": "1000",
            "IM_V2_DATABASE_IDLE_TRANSACTION_TIMEOUT_MS": "2000",
        ]))
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let eventLoop = group.next()
        let logger = Logger(label: "test.room-core-authority")
        let previous = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let next = V2ActorHostIdentity(hostID: previous.hostID, incarnationID: UUID())
        let excluded = UUID()
        var inspector: PostgresConnection?
        var active: GatewaySingleRoomCoreAuthority?
        do {
            let connection = try await PostgresConnection.connect(on: eventLoop,
                configuration: SQLPostgresConfiguration(url: url).coreConfiguration, id: 1, logger: logger)
            inspector = connection
            let initial = try await connection.query("""
                SELECT epoch=0 AND incarnation IS NULL FROM im_v2.room_core_writer WHERE singleton
                """, logger: logger).collect().map { try $0.decode(Bool.self) }
            try #require(initial == [true], "Use a fresh authority test database")

            func acquire(_ identity: V2ActorHostIdentity) async throws -> GatewaySingleRoomCoreAuthority {
                try await GatewaySingleRoomCoreAuthority.acquire(url: url, identity: identity, eventLoop: eventLoop,
                    policy: policy, qualification: .standalone(), logger: logger)
            }

            active = try await acquire(previous)
            #expect(active?.epoch == 1)
            await #expect(throws: GatewaySingleRoomCoreAuthority.StartupError.writerAlreadyRunning) {
                let unexpected = try await acquire(next)
                try await unexpected.release()
            }
            try await active?.release()
            active = nil

            _ = try await connection.query("""
                UPDATE im_v2.room_core_writer SET incarnation=\(excluded) WHERE singleton AND incarnation IS NULL
                """, logger: logger).collect()
            await #expect(throws: GatewaySingleRoomCoreAuthority.StartupError.previousWriterRequiresExclusion) {
                let unexpected = try await acquire(next)
                try await unexpected.release()
            }
            let unchanged = try await connection.query("""
                SELECT epoch=1 AND incarnation=\(excluded) FROM im_v2.room_core_writer WHERE singleton
                """, logger: logger).collect().map { try $0.decode(Bool.self) }
            #expect(unchanged == [true])
            _ = try await connection.query("""
                UPDATE im_v2.room_core_writer SET incarnation=NULL WHERE singleton AND incarnation=\(excluded)
                """, logger: logger).collect()

            active = try await acquire(next)
            #expect(active?.epoch == 2)
            try await active?.release()
            active = nil
            try await connection.close()
            inspector = nil
            try await group.shutdownGracefully()
        } catch {
            try? await active?.release()
            if let inspector {
                _ = try? await inspector.query("""
                    UPDATE im_v2.room_core_writer SET incarnation=NULL WHERE singleton AND incarnation=\(excluded)
                    """, logger: logger).collect()
                try? await inspector.close()
            }
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

private struct AuthorityTestEnvironment: V2RuntimeEnvironment {
    let values: [String: String]
    func value(for key: String) -> String? { values[key] }
}
