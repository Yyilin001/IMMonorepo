import CLibPQ
import Dispatch
import Foundation
import IMV2ServerContracts
import NIOCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

package enum V2RoomCDCConnectionError: Error {
    case invalidConnectionURL
    case connectionFailed
    case timedOut
    case invalidCommandResult
    case serverRejected(sqlState: String?)
    case streamClosed
}

package struct V2RoomCDCSnapshot: Sendable {
    package let startLSN: UInt64
    package let name: String
}

/// A dedicated libpq connection, owned by one replication task. Query and COPY
/// use nonblocking libpq APIs. DNS and socket readiness waits run off the Swift
/// executor; this connection never holds a pooled SQL connection.
package final class V2PgLogicalConnection {
    package static let slot = "imv2_room_dispatch"
    package static let publication = "imv2_room_dispatch"
    private static let connectionQueue = DispatchQueue(label: "imv2.room-cdc.connect", qos: .utility)
    private static let readinessQueue = DispatchQueue(label: "imv2.room-cdc.readiness", qos: .utility)

    private let handle: OpaquePointer

    private init(handle: OpaquePointer) { self.handle = handle }
    deinit { PQfinish(handle) }

    package static nonisolated(nonsending) func connect(
        databaseURL: String,
        deadline: ContinuousClock.Instant
    ) async throws -> V2PgLogicalConnection {
        let replicationURL = try configuredReplicationURL(databaseURL)
        let address: UInt? = await withCheckedContinuation { continuation in
            connectionQueue.async {
                let pointer = replicationURL.withCString { PQconnectStart($0) }
                continuation.resume(returning: pointer.map { UInt(bitPattern: $0) })
            }
        }
        guard let address, let handle = OpaquePointer(bitPattern: address) else {
            throw V2RoomCDCConnectionError.connectionFailed
        }
        let connection = V2PgLogicalConnection(handle: handle)
        guard PQstatus(handle) != CONNECTION_BAD else { throw V2RoomCDCConnectionError.connectionFailed }
        // libpq behaves as if the initial poll returned WRITING.
        var events = Int16(POLLOUT)
        while true {
            guard try await connection.wait(for: events, until: deadline) else {
                throw V2RoomCDCConnectionError.timedOut
            }
            switch PQconnectPoll(handle) {
            case PGRES_POLLING_READING: events = Int16(POLLIN)
            case PGRES_POLLING_WRITING: events = Int16(POLLOUT)
            case PGRES_POLLING_OK:
                guard PQsetnonblocking(handle, 1) == 0 else { throw V2RoomCDCConnectionError.connectionFailed }
                return connection
            default: throw V2RoomCDCConnectionError.connectionFailed
            }
        }
    }

    /// Compares the replication route with the SQL pool's actual database.
    nonisolated(nonsending) func sourceID(deadline: ContinuousClock.Instant) async throws -> UUID {
        let command = "SELECT source_id FROM im_v2.room_dispatch_cdc_checkpoint WHERE singleton"
        guard let result = try await query(command, deadline: deadline) else {
            throw V2RoomCDCConnectionError.invalidCommandResult
        }
        defer { PQclear(result) }
        try check(result, status: PGRES_TUPLES_OK)
        guard PQntuples(result) == 1, let id = cell(result, column: 0).flatMap(UUID.init(uuidString:)) else {
            throw V2RoomCDCConnectionError.invalidCommandResult
        }
        try await finishQuery(deadline: deadline)
        return id
    }

    private static func configuredReplicationURL(_ databaseURL: String) throws -> String {
        guard var url = URLComponents(string: databaseURL),
              let scheme = url.scheme, ["postgres", "postgresql"].contains(scheme) else {
            throw V2RoomCDCConnectionError.invalidConnectionURL
        }
        let options = url.queryItems ?? []
        let tlsMode = options.last(where: { $0.name == "sslmode" })?.value ?? "verify-full"
        // libpq's default prefer mode does not authenticate a TLS server.
        // Plaintext local connections opt in explicitly with sslmode=disable.
        guard tlsMode == "verify-full" || tlsMode == "disable" else {
            throw V2RoomCDCConnectionError.invalidConnectionURL
        }
        url.queryItems = options.filter { !["sslmode", "replication", "application_name"].contains($0.name) } + [
            URLQueryItem(name: "sslmode", value: tlsMode),
            URLQueryItem(name: "replication", value: "database"),
            URLQueryItem(name: "application_name", value: "imv2-room-cdc")
        ]
        guard let value = url.string else { throw V2RoomCDCConnectionError.invalidConnectionURL }
        return value
    }

    /// Import this snapshot in a separate SQL transaction before issuing any
    /// other command or releasing this connection.
    package nonisolated(nonsending) func createSlot(
        deadline: ContinuousClock.Instant
    ) async throws -> V2RoomCDCSnapshot {
        let command = "CREATE_REPLICATION_SLOT \(Self.slot) LOGICAL pgoutput (SNAPSHOT 'export')"
        guard let result = try await query(command, deadline: deadline) else {
            throw V2RoomCDCConnectionError.invalidCommandResult
        }
        defer { PQclear(result) }
        try check(result, status: PGRES_TUPLES_OK)
        guard PQntuples(result) == 1, PQnfields(result) == 4,
              let lsn = cell(result, column: 1).flatMap(Self.parseLSN),
              let name = cell(result, column: 2), !name.isEmpty,
              name.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0)
                  || (97...102).contains($0) || $0 == 45 }) else {
            throw V2RoomCDCConnectionError.invalidCommandResult
        }
        try await finishQuery(deadline: deadline)
        return V2RoomCDCSnapshot(startLSN: lsn, name: name)
    }

    package nonisolated(nonsending) func dropSlot(deadline: ContinuousClock.Instant) async throws {
        guard let result = try await query("DROP_REPLICATION_SLOT \(Self.slot)", deadline: deadline) else {
            throw V2RoomCDCConnectionError.invalidCommandResult
        }
        defer { PQclear(result) }
        try check(result, status: PGRES_COMMAND_OK)
        try await finishQuery(deadline: deadline)
    }

    package nonisolated(nonsending) func startStreaming(
        from lsn: UInt64,
        deadline: ContinuousClock.Instant
    ) async throws {
        let position = Self.formatLSN(lsn)
        let command = """
            START_REPLICATION SLOT \(Self.slot) LOGICAL \(position)
            (proto_version '1', publication_names '\(Self.publication)', binary 'true', streaming 'false', messages 'true')
            """
        guard let result = try await query(command, deadline: deadline) else {
            throw V2RoomCDCConnectionError.invalidCommandResult
        }
        defer { PQclear(result) }
        try check(result, status: PGRES_COPY_BOTH)
    }

    package nonisolated(nonsending) func readFrame(until deadline: ContinuousClock.Instant) async throws -> ByteBuffer? {
        while true {
            try Task.checkCancellation()
            var copy: UnsafeMutablePointer<CChar>?
            let size = PQgetCopyData(handle, &copy, 1)
            if size > 0, let copy {
                defer { PQfreemem(copy) }
                // The largest published value is the bounded UUID array.
                // Reject an unexpected oversized COPY message before copying it.
                guard size <= 64 * 1_024 else { throw V2RoomCDCError.malformedReplicationFrame }
                let bytes = UnsafeRawBufferPointer(start: copy, count: Int(size))
                return ByteBuffer(bytes: bytes)
            }
            if size == -1 {
                if let result = try await readResult(deadline: deadline) {
                    defer { PQclear(result) }
                    try check(result, status: PGRES_COMMAND_OK)
                }
                throw V2RoomCDCConnectionError.streamClosed
            }
            guard size == 0 else { throw V2RoomCDCConnectionError.connectionFailed }
            guard try await wait(for: Int16(POLLIN), until: deadline) else { return nil }
            try consumeInput()
        }
    }

    /// Only call with the end of the last durably handled transaction, or a
    /// previously confirmed position when answering a keepalive.
    package nonisolated(nonsending) func confirm(through lsn: UInt64, deadline: ContinuousClock.Instant) async throws {
        var status = ByteBufferAllocator().buffer(capacity: 34)
        status.writeInteger(UInt8(114)) // r: standby status update
        status.writeInteger(lsn)
        status.writeInteger(lsn)
        status.writeInteger(lsn)
        status.writeInteger(try V2PersistenceTimestamp(date: Date()).microseconds)
        status.writeInteger(UInt8(0))
        while true {
            let outcome = status.withUnsafeReadableBytes { buffer in
                PQputCopyData(handle, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(buffer.count))
            }
            if outcome == 1 { break }
            guard outcome == 0 else { throw V2RoomCDCConnectionError.connectionFailed }
            try await flush(deadline: deadline)
        }
        try await flush(deadline: deadline)
    }

    private nonisolated(nonsending) func query(
        _ command: String,
        deadline: ContinuousClock.Instant
    ) async throws -> OpaquePointer? {
        try Task.checkCancellation()
        guard PQsendQuery(handle, command) == 1 else { throw V2RoomCDCConnectionError.connectionFailed }
        try await flush(deadline: deadline)
        return try await readResult(deadline: deadline)
    }

    private nonisolated(nonsending) func readResult(deadline: ContinuousClock.Instant) async throws -> OpaquePointer? {
        try consumeInput()
        while PQisBusy(handle) == 1 {
            guard try await wait(for: Int16(POLLIN), until: deadline) else { throw V2RoomCDCConnectionError.timedOut }
            try consumeInput()
        }
        return PQgetResult(handle)
    }

    private nonisolated(nonsending) func finishQuery(deadline: ContinuousClock.Instant) async throws {
        if let result = try await readResult(deadline: deadline) {
            PQclear(result)
            throw V2RoomCDCConnectionError.invalidCommandResult
        }
    }

    private nonisolated(nonsending) func flush(deadline: ContinuousClock.Instant) async throws {
        while true {
            try Task.checkCancellation()
            switch PQflush(handle) {
            case 0: return
            case 1:
                guard try await wait(for: Int16(POLLOUT | POLLIN), until: deadline) else {
                    throw V2RoomCDCConnectionError.timedOut
                }
                try consumeInput()
            default: throw V2RoomCDCConnectionError.connectionFailed
            }
        }
    }

    private func consumeInput() throws {
        guard PQconsumeInput(handle) == 1 else { throw V2RoomCDCConnectionError.connectionFailed }
    }

    private func check(_ result: OpaquePointer, status: ExecStatusType) throws {
        guard PQresultStatus(result) == status else {
            let state = PQresultErrorField(result, 67).map { String(cString: $0) } // PG_DIAG_SQLSTATE
            throw V2RoomCDCConnectionError.serverRejected(sqlState: state)
        }
    }

    private func cell(_ result: OpaquePointer, column: Int32) -> String? {
        guard PQgetisnull(result, 0, column) == 0, let value = PQgetvalue(result, 0, column) else { return nil }
        return String(cString: value)
    }

    static func formatLSN(_ value: UInt64) -> String {
        "\(String(value >> 32, radix: 16))/\(String(value & 0xFFFF_FFFF, radix: 16))"
    }

    static func parseLSN(_ value: String) -> UInt64? {
        let parts = value.split(separator: "/")
        guard parts.count == 2, let high = UInt32(parts[0], radix: 16), let low = UInt32(parts[1], radix: 16) else {
            return nil
        }
        return UInt64(high) << 32 | UInt64(low)
    }

    private nonisolated(nonsending) func wait(for events: Int16, until deadline: ContinuousClock.Instant) async throws -> Bool {
        let socket = PQsocket(handle)
        guard socket >= 0 else { throw V2RoomCDCConnectionError.connectionFailed }
        while true {
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            let parts = min(remaining, .milliseconds(100)).components
            let milliseconds = max(1, Int32(parts.attoseconds / 1_000_000_000_000_000))
            let ready: Int32 = await withCheckedContinuation { continuation in
                Self.readinessQueue.async {
                    var descriptor = pollfd(fd: socket, events: events, revents: 0)
                    let result = poll(&descriptor, 1, milliseconds)
                    continuation.resume(returning: result < 0 && errno == EINTR ? 0 : result)
                }
            }
            try Task.checkCancellation()
            guard ready >= 0 else { throw V2RoomCDCConnectionError.connectionFailed }
            if ready > 0 { return true }
        }
    }
}
