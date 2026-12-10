import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit

public struct UserProjectionWorkerReport: Equatable, Sendable {
    public let claimed: Bool
    public let appliedRecordCount: Int
    public let failedRecordCount: Int
    public let pausedUserCount: Int

    public init(
        claimed: Bool,
        appliedRecordCount: Int,
        failedRecordCount: Int = 0,
        pausedUserCount: Int = 0
    ) {
        self.claimed = claimed
        self.appliedRecordCount = appliedRecordCount
        self.failedRecordCount = failedRecordCount
        self.pausedUserCount = pausedUserCount
    }
}

/// 把有界且连续的同步日志批次折叠为规范当前快照条目。
///
/// 整个短事务期间都会锁定检查点行，因此多个网关进程可以安全地并发运行该工作器。
public struct PostgresUserProjectionWorker: Sendable {
    private let database: any Database
    private let schema: String
    private let batchSize: Int
    private let retryPolicy: DurableRetryPolicy

    public init(
        database: any Database,
        schema: String = "im",
        batchSize: Int = 100,
        retryPolicy: DurableRetryPolicy = .standard
    ) {
        precondition(batchSize > 0)
        precondition(schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil)
        self.database = database
        self.schema = schema
        self.batchSize = batchSize
        self.retryPolicy = retryPolicy
    }

    public func runOnce(now: Date = Date()) async throws -> UserProjectionWorkerReport {
        try Task.checkCancellation()
        guard postgresTimestampCanEncode(now) else { throw UserProjectionWorkerError.corruptPersistence }
        do {
            return try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw UserProjectionWorkerError.corruptPersistence
            }
            guard let checkpoint = try await sql.raw("""
                SELECT checkpoint.user_id, checkpoint.projected_sequence, ready.revision AS ready_revision
                FROM \(unsafeRaw: table("user_projection_ready")) AS ready
                JOIN \(unsafeRaw: table("user_projection_checkpoints")) AS checkpoint
                  ON checkpoint.user_id = ready.user_id
                WHERE ready.available_at <= \(bind: now)
                  AND checkpoint.state = 'ready'
                  AND (checkpoint.next_attempt_at IS NULL OR checkpoint.next_attempt_at <= \(bind: now))
                ORDER BY ready.available_at, ready.enqueued_at, ready.user_id
                FOR UPDATE OF checkpoint SKIP LOCKED
                LIMIT 1
                """).first(decoding: ProjectionCheckpointRow.self) else {
                return .init(claimed: false, appliedRecordCount: 0)
            }
            let rows = try await sql.raw("""
                SELECT log.user_sync_sequence, log.source_event_id, log.projection_kind,
                       log.payload, log.created_at
                FROM \(unsafeRaw: table("user_sync_log")) AS log
                WHERE log.user_id = \(bind: checkpoint.userID)
                  AND log.user_sync_sequence > \(bind: checkpoint.projectedSequence)
                ORDER BY log.user_sync_sequence
                LIMIT \(bind: batchSize)
                """).all(decoding: ProjectionSyncRow.self)
            guard checkpoint.projectedSequence >= 0 else { throw UserProjectionWorkerError.corruptPersistence }
            var lastApplied = checkpoint.projectedSequence
            var rowIndex = 0
            while rowIndex < rows.count {
                let row = rows[rowIndex]
                try Task.checkCancellation()
                guard lastApplied < Int64.max, row.sequence == lastApplied + 1 else {
                    throw UserProjectionWorkerError.corruptPersistence
                }
                if row.projectionKind == "room_head" {
                    var end = rowIndex + 1
                    while end < rows.count && rows[end].projectionKind == "room_head" { end += 1 }
                    let heads = Array(rows[rowIndex..<end])
                    for (offset, head) in heads.enumerated() {
                        guard head.sequence == lastApplied + Int64(offset) + 1 else { throw UserProjectionWorkerError.corruptPersistence }
                    }
                    try await applyRoomHeads(heads, checkpoint: checkpoint, sql: sql)
                    lastApplied = heads[heads.count-1].sequence; rowIndex = end
                    continue
                }
                if ["message", "group_capability", "moderation"].contains(row.projectionKind) {
                    throw ProjectionApplyFailure(userID: checkpoint.userID,
                        expectedCheckpoint: checkpoint.projectedSequence, failedSequence: row.sequence,
                        sourceEventID: row.sourceEventID, code: "public_content_in_personal_stream")
                }
                guard let payload = row.payload,
                      !payload.isEmpty
                else {
                    throw ProjectionApplyFailure(
                        userID: checkpoint.userID,
                        expectedCheckpoint: checkpoint.projectedSequence,
                        failedSequence: row.sequence,
                        sourceEventID: row.sourceEventID,
                        code: "missing_payload"
                    )
                }
                do {
                    try await apply(
                        record: .init(sequence: UInt64(row.sequence), sourceEventID: .init(row.sourceEventID.uuidString), projectionKind: row.projectionKind, payload: payload),
                        userID: checkpoint.userID, createdAt: row.createdAt, sql: sql
                    )
                } catch UserProjectionWorkerError.invalidPayload {
                    throw ProjectionApplyFailure(
                        userID: checkpoint.userID,
                        expectedCheckpoint: checkpoint.projectedSequence,
                        failedSequence: row.sequence,
                        sourceEventID: row.sourceEventID,
                        code: "invalid_payload"
                    )
                } catch is SnapshotProjectionV3Error {
                    throw ProjectionApplyFailure(
                        userID: checkpoint.userID,
                        expectedCheckpoint: checkpoint.projectedSequence,
                        failedSequence: row.sequence,
                        sourceEventID: row.sourceEventID,
                        code: "invalid_projection_key"
                    )
                }
                lastApplied = row.sequence
                rowIndex += 1
            }
            try await sql.raw("""
                WITH advanced AS (
                    UPDATE \(unsafeRaw: table("user_projection_checkpoints"))
                    SET projected_sequence = \(bind: lastApplied), state = 'ready',
                        failure_count = 0, failed_sequence = NULL,
                        next_attempt_at = NULL, last_failure_code = NULL,
                        paused_at = NULL, updated_at = \(bind: now)
                    WHERE user_id = \(bind: checkpoint.userID)
                    RETURNING user_id, projected_sequence
                ), completed AS (
                    DELETE FROM \(unsafeRaw: table("user_projection_ready")) AS ready
                    USING advanced
                    WHERE ready.user_id = advanced.user_id
                      AND ready.revision = \(bind: checkpoint.readyRevision)
                      AND NOT EXISTS (
                          SELECT 1 FROM \(unsafeRaw: table("user_sync_log")) log
                          WHERE log.user_id=advanced.user_id
                            AND log.user_sync_sequence>advanced.projected_sequence)
                    RETURNING ready.user_id
                )
                UPDATE \(unsafeRaw: table("user_projection_ready")) AS ready
                SET available_at = \(bind: now), updated_at = \(bind: now)
                FROM advanced
                WHERE ready.user_id=advanced.user_id
                  AND ready.revision=\(bind: checkpoint.readyRevision)
                  AND EXISTS (
                      SELECT 1 FROM \(unsafeRaw: table("user_sync_log")) log
                      WHERE log.user_id=advanced.user_id
                        AND log.user_sync_sequence>advanced.projected_sequence)
                """).run()
            return .init(claimed: true, appliedRecordCount: rows.count)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as ProjectionApplyFailure {
            return try await recordFailure(failure, now: now)
        }
    }

    private func recordFailure(
        _ failure: ProjectionApplyFailure,
        now: Date
    ) async throws -> UserProjectionWorkerReport {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase,
                  let checkpoint = try await sql.raw("""
                    SELECT failure_count
                    FROM \(unsafeRaw: table("user_projection_checkpoints"))
                    WHERE user_id = \(bind: failure.userID)
                      AND projected_sequence = \(bind: failure.expectedCheckpoint)
                      AND state = 'ready'
                    FOR UPDATE
                    """).first(decoding: ProjectionFailureCountRow.self)
            else {
                // 我方事务回滚后，另一工作器已推进或暂停该用户。
                // 失败的认领仍代表有用工作，但不能覆盖较新的检查点状态。
                return .init(claimed: true, appliedRecordCount: 0)
            }
            guard checkpoint.failureCount < Int64.max else {
                throw UserProjectionWorkerError.corruptPersistence
            }
            let attempt = Int(clamping: checkpoint.failureCount + 1)
            let disposition: DurableRetryDisposition = failure.code == "public_content_in_personal_stream"
                ? .pause : retryPolicy.disposition(attempt: attempt, claimToken: failure.sourceEventID, now: now)
            switch disposition {
            case .retry(let nextAttemptAt):
                guard postgresFutureTimestamp(now: now, interval: nextAttemptAt.timeIntervalSince(now)) != nil else {
                    throw UserProjectionWorkerError.corruptPersistence
                }
                try await sql.raw("""
                    UPDATE \(unsafeRaw: table("user_projection_checkpoints"))
                    SET failure_count = \(bind: attempt),
                        failed_sequence = \(bind: failure.failedSequence),
                        next_attempt_at = \(bind: nextAttemptAt),
                        last_failure_code = \(bind: failure.code),
                        updated_at = \(bind: now)
                    WHERE user_id = \(bind: failure.userID)
                    """).run()
                try await sql.raw("""
                    INSERT INTO \(unsafeRaw: table("user_projection_ready"))
                        (user_id, available_at, enqueued_at, updated_at)
                    VALUES (\(bind: failure.userID), \(bind: nextAttemptAt),
                            \(bind: now), \(bind: now))
                    ON CONFLICT (user_id) DO UPDATE
                    SET available_at = EXCLUDED.available_at,
                        updated_at = EXCLUDED.updated_at
                    """).run()
                return .init(claimed: true, appliedRecordCount: 0, failedRecordCount: 1)
            case .pause:
                try await sql.raw("""
                    UPDATE \(unsafeRaw: table("user_projection_checkpoints"))
                    SET state = 'paused', failure_count = \(bind: attempt),
                        failed_sequence = \(bind: failure.failedSequence),
                        next_attempt_at = NULL,
                        last_failure_code = \(bind: failure.code),
                        paused_at = \(bind: now), updated_at = \(bind: now)
                    WHERE user_id = \(bind: failure.userID)
                    """).run()
                try await sql.raw("""
                    DELETE FROM \(unsafeRaw: table("user_projection_ready"))
                    WHERE user_id = \(bind: failure.userID)
                    """).run()
                return .init(
                    claimed: true,
                    appliedRecordCount: 0,
                    failedRecordCount: 1,
                    pausedUserCount: 1
                )
            }
        }
    }

    private func apply(
        record: ClientLikeRecord,
        userID: UUID,
        createdAt: PersistenceTimestamp,
        sql: any SQLDatabase
    ) async throws {
        guard !record.payload.isEmpty,
              let wire = try? IMPersonalSyncPayload(serializedBytes: record.payload),
              wire.unknownFields.data.isEmpty,
              !wire.isOutboxOnlyCandidate,
              wire.projectionKind == record.projectionKind
        else {
            throw UserProjectionWorkerError.invalidPayload
        }
        let scopeRoom: UUID?
        do {
            scopeRoom = try wire.scopeRoomUUID()
        } catch {
            throw UserProjectionWorkerError.invalidPayload
        }
        if record.projectionKind != "room", record.projectionKind != "membership",
           let room = scopeRoom,
           try await sql.raw("""
               SELECT TRUE AS revoked FROM \(unsafeRaw: table("user_projection_versions"))
               WHERE user_id = \(bind: userID) AND projection_kind = 'room' AND scope_room_id = \(bind: room)
                 AND valid_to_sequence IS NULL AND viewer_is_member = FALSE
               """).first(decoding: ProjectionRoomRevocationRow.self) != nil { return }

        switch wire.kind {
        case .groupCreated?, .membershipChanged?, .ownershipTransferred?, .groupDissolved?:
            try await applyMembership(record: record, wire: wire, userID: userID, createdAt: createdAt, sql: sql)
            return

        case .relationship(let incoming)?:
            _ = try decodeUUID(incoming.targetUserID)
            guard RealtimeWirePrimitivesCodec.decode(relationshipState: incoming.state) != nil else {
                throw UserProjectionWorkerError.invalidPayload
            }
            if incoming.hasRequestedByUserID {
                _ = try decodeUUID(incoming.requestedByUserID)
            }

        case .userBlock(let incoming)?:
            _ = try decodeUUID(incoming.targetUserID)

        case .strangerMessagePermission(let incoming)?:
            let revision = try positiveRevision(incoming.revision)
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                guard case .strangerMessagePermission(let current)? = prior.wire.kind else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                let currentRevision = try positiveRevision(current.revision)
                if revision < currentRevision { return }
                if revision == currentRevision {
                    guard incoming == current else { throw UserProjectionWorkerError.invalidPayload }
                    return
                }
            }

        case .userAddPermission(let incoming)?:
            let revision = try positiveRevision(incoming.revision)
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                guard case .userAddPermission(let current)? = prior.wire.kind else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                let currentRevision = try positiveRevision(current.revision)
                if revision < currentRevision { return }
                if revision == currentRevision {
                    guard incoming == current else { throw UserProjectionWorkerError.invalidPayload }
                    return
                }
            }

        case .liveActivityPreferences(let incoming)?:
            let revision = try positiveRevision(incoming.revision)
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                guard case .liveActivityPreferences(let current)? = prior.wire.kind else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                let currentRevision = try positiveRevision(current.revision)
                if revision < currentRevision { return }
                if revision == currentRevision {
                    guard incoming == current else { throw UserProjectionWorkerError.invalidPayload }
                    return
                }
            }

        case .readReceiptPreferences(let incoming)?:
            _ = try positiveRevision(incoming.preferenceRevision)
            guard incoming.updatedAtMs >= 0 else { throw UserProjectionWorkerError.invalidPayload }
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                guard case .readReceiptPreferences(let current)? = prior.wire.kind,
                      current.updatedAtMs >= 0 else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                _ = try positiveRevision(current.preferenceRevision)
                if incoming.preferenceRevision < current.preferenceRevision { return }
                if incoming.preferenceRevision == current.preferenceRevision {
                    guard incoming == current else { throw UserProjectionWorkerError.invalidPayload }
                    return
                }
            }

        case .roomHead?:
            let (incoming, _) = try decodeAccountRoomHead(record.payload)
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                let (current, _) = try decodeAccountRoomHead(try serializePayload(prior.wire))
                if incoming.roomSequence < current.roomSequence { return }
                if incoming.roomSequence == current.roomSequence {
                    guard incoming == current else { throw UserProjectionWorkerError.invalidPayload }
                    return
                }
                guard incoming.membershipRevision >= current.membershipRevision else {
                    throw UserProjectionWorkerError.invalidPayload
                }
            }

        case .ownReadWatermark(let incoming)?:
            _ = try decodeUUID(incoming.roomID)
            _ = try positiveRevision(incoming.readThroughRoomSequence)
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                guard case .ownReadWatermark(let current)? = prior.wire.kind else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                _ = try positiveRevision(current.readThroughRoomSequence)
                guard incoming.readThroughRoomSequence > current.readThroughRoomSequence ||
                    (incoming.readThroughRoomSequence == current.readThroughRoomSequence &&
                     incoming.recordedAtMs > current.recordedAtMs) else { return }
            }

        case .directSendingCapability(let incoming)?:
            _ = try decodeUUID(incoming.roomID)
            _ = try positiveRevision(incoming.stateVersion)
            guard incoming.updatedAtMs >= 0 else { throw UserProjectionWorkerError.invalidPayload }
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                guard case .directSendingCapability(let current)? = prior.wire.kind,
                      current.updatedAtMs >= 0 else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                _ = try positiveRevision(current.stateVersion)
                if incoming.stateVersion < current.stateVersion { return }
                if incoming.stateVersion == current.stateVersion {
                    guard incoming == current else { throw UserProjectionWorkerError.invalidPayload }
                    return
                }
            }

        case .directRoomProfile(let incoming)?:
            _ = try decodeUUID(incoming.roomID)
            let targetUserID = try decodeUUID(incoming.targetUserID)
            _ = try positiveRevision(incoming.revision)
            guard RealtimeWirePrimitivesCodec.decode(accountKind: incoming.accountKind) != nil,
                  incoming.updatedAtMs >= 0,
                  incoming.roomCreatedAtMs >= 0
            else {
                throw UserProjectionWorkerError.invalidPayload
            }
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                guard case .directRoomProfile(let current)? = prior.wire.kind,
                      let currentTarget = try? decodeUUID(current.targetUserID),
                      RealtimeWirePrimitivesCodec.decode(accountKind: current.accountKind) != nil,
                      current.updatedAtMs >= 0,
                      current.roomCreatedAtMs >= 0
                else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                _ = try positiveRevision(current.revision)
                guard targetUserID == currentTarget,
                      incoming.roomCreatedAtMs == current.roomCreatedAtMs else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                if incoming.revision < current.revision { return }
                if incoming.revision == current.revision {
                    guard incoming == current else { throw UserProjectionWorkerError.invalidPayload }
                    return
                }
            }

        case .directReadReceipt(let incoming)?:
            _ = try decodeUUID(incoming.roomID)
            let readerUserID = try decodeUUID(incoming.readerUserID)
            guard incoming.readThroughRoomSequence <= UInt64(Int64.max),
                  incoming.readerPreferenceRevision <= UInt64(Int64.max),
                  incoming.viewerPreferenceRevision <= UInt64(Int64.max),
                  incoming.isVisible || incoming.readThroughRoomSequence == 0
            else {
                throw UserProjectionWorkerError.invalidPayload
            }
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                guard case .directReadReceipt(let current)? = prior.wire.kind,
                      let currentReader = try? decodeUUID(current.readerUserID),
                      current.readThroughRoomSequence <= UInt64(Int64.max),
                      current.readerPreferenceRevision <= UInt64(Int64.max),
                      current.viewerPreferenceRevision <= UInt64(Int64.max),
                      current.isVisible || current.readThroughRoomSequence == 0
                else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                guard readerUserID == currentReader else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                let older = incoming.readerPreferenceRevision < current.readerPreferenceRevision ||
                    incoming.viewerPreferenceRevision < current.viewerPreferenceRevision
                let newer = incoming.readerPreferenceRevision > current.readerPreferenceRevision ||
                    incoming.viewerPreferenceRevision > current.viewerPreferenceRevision
                guard !(older && newer) else { throw UserProjectionWorkerError.invalidPayload }
                if older { return }
                if !newer {
                    guard incoming.isVisible == current.isVisible else {
                        throw UserProjectionWorkerError.invalidPayload
                    }
                    if !incoming.isVisible { return }
                    if incoming.readThroughRoomSequence < current.readThroughRoomSequence { return }
                    if incoming.readThroughRoomSequence == current.readThroughRoomSequence,
                       incoming.recordedAtMs <= current.recordedAtMs { return }
                }
            }

        case .favoriteSnapshot(let incoming)?:
            guard let change = try? RealtimeWirePrimitivesCodec.decode(favoriteChange: incoming) else {
                throw UserProjectionWorkerError.invalidPayload
            }
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if change.snapshot == nil {
                try await remove(key: key, at: record.sequence, userID: userID, sql: sql)
                return
            }

        case .conversationState(let incoming)?:
            _ = try decodeUUID(incoming.roomID)
            let revision = try positiveRevision(incoming.revision)
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                guard case .conversationState(let current)? = prior.wire.kind else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                let currentRevision = try positiveRevision(current.revision)
                if revision < currentRevision { return }
                if revision == currentRevision {
                    guard incoming == current else { throw UserProjectionWorkerError.invalidPayload }
                    return
                }
            }

        case .contactAlias(let incoming)?:
            _ = try decodeUUID(incoming.targetUserID)
            let revision = try positiveRevision(incoming.revision)
            let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
            if let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql) {
                guard case .contactAlias(let current)? = prior.wire.kind else {
                    throw UserProjectionWorkerError.invalidPayload
                }
                let currentRevision = try positiveRevision(current.revision)
                if revision < currentRevision { return }
                if revision == currentRevision {
                    guard incoming == current else { throw UserProjectionWorkerError.invalidPayload }
                    return
                }
            }

        case .timelineActivity(let incoming)?:
            _ = try decodeUUID(incoming.roomID)
            switch incoming.kind {
            case .directMessageRestricted, .systemAccountReadOnly:
                break
            case .unspecified, .UNRECOGNIZED:
                throw UserProjectionWorkerError.invalidPayload
            }

        case .profileInvalidation(let incoming)?:
            _ = try decodeUUID(incoming.userID)
            guard RealtimeWirePrimitivesCodec.decode(profileState: incoming.profileState) != nil else {
                throw UserProjectionWorkerError.invalidPayload
            }

        case .directReadReceiptCandidate?, nil:
            throw UserProjectionWorkerError.invalidPayload
        }

        let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
        if wire.representsSnapshotAbsence {
            try await remove(key: key, at: record.sequence, userID: userID, sql: sql)
            return
        }
        let deterministic = try serializePayload(wire)
        try await replace(
            key: key,
            record: record,
            payload: deterministic,
            scopeRoomID: scopeRoom,
            viewerIsMember: nil,
            userID: userID,
            createdAt: createdAt,
            sql: sql
        )
    }

    private func applyMembership(
        record: ClientLikeRecord,
        wire: IMPersonalSyncPayload,
        userID: UUID,
        createdAt: PersistenceTimestamp,
        sql: any SQLDatabase
    ) async throws {
        let info = try extractMembershipInfo(from: wire, viewerUserID: userID)
        let key = try snapshotKey(for: wire, sourceEventID: record.sourceEventID)
        let prior = try await currentPayloadIfPresent(key: key, userID: userID, sql: sql)

        let priorInfo: MembershipInfo?
        if let prior {
            priorInfo = try extractMembershipInfo(from: prior.wire, viewerUserID: userID)
        } else {
            priorInfo = nil
        }

        let priorWasOwn = priorInfo?.targetUserID == userID
        var ownRevision: Int64
        var ownSourceUUID: UUID?
        var isMember: Bool
        if let viewer = prior?.wire.snapshotViewerMembership {
            guard let rev = Int64(exactly: viewer.viewerMembershipRevision), rev >= 0 else {
                throw UserProjectionWorkerError.invalidPayload
            }
            ownRevision = rev
            ownSourceUUID = viewer.viewerMembershipSourceEventID.isEmpty
                ? prior?.sourceEventID
                : try decodeUUID(viewer.viewerMembershipSourceEventID)
            isMember = viewer.viewerIsMember
        } else {
            ownRevision = priorWasOwn ? (priorInfo?.revision ?? 0) : 0
            ownSourceUUID = prior?.sourceEventID
            isMember = !(priorWasOwn && priorInfo?.actionIsAdd == false)
        }

        guard let recordSourceUUID = record.sourceEventID.uuidValue else {
            throw UserProjectionWorkerError.invalidPayload
        }
        if info.targetUserID == userID {
            if info.revision < ownRevision { return }
            if info.revision == ownRevision {
                guard ownSourceUUID == recordSourceUUID,
                      isMember == info.actionIsAdd else { throw UserProjectionWorkerError.invalidPayload }
                return
            }
            ownRevision = info.revision
            ownSourceUUID = recordSourceUUID
            isMember = info.actionIsAdd
        } else {
            // 其他成员的变更不能恢复此用户已撤销的成员资格。
            guard isMember else { return }
            if let previousRevision = priorInfo?.revision,
               info.revision <= previousRevision { return }
        }
        if !isMember {
            try await removeRoomScope(roomID: info.roomID, at: record.sequence, userID: userID, sql: sql)
        }
        // 在快照中保留房间身份的否定记录；上方已关闭其作用域的内容。
        var updatedWire = wire
        if ownRevision > 0, let ownSourceUUID {
            var viewer = IMSnapshotViewerMembership()
            viewer.viewerMembershipRevision = UInt64(ownRevision)
            viewer.viewerMembershipSourceEventID = ownSourceUUID.wireBytes
            viewer.viewerIsMember = isMember
            updatedWire = wire.withSnapshotViewerMembership(viewer)
        } else {
            updatedWire = wire.withSnapshotViewerMembership(nil)
        }
        let stateData = try serializePayload(updatedWire)
        try await replace(
            key: key,
            record: record,
            payload: stateData,
            scopeRoomID: info.roomID,
            viewerIsMember: isMember,
            userID: userID,
            createdAt: createdAt,
            sql: sql
        )
    }

    private struct MembershipInfo {
        let roomID: UUID
        let targetUserID: UUID?
        let actionIsAdd: Bool
        let revision: Int64
    }

    private func extractMembershipInfo(from wire: IMPersonalSyncPayload, viewerUserID: UUID) throws -> MembershipInfo {
        switch wire.kind {
        case .groupCreated(let v)?:
            let roomID = try decodeUUID(v.roomID)
            _ = try decodeUUID(v.ownerUserID)
            guard RealtimeWirePrimitivesCodec.decode(capacityClass: v.capacityClass) != nil else {
                throw UserProjectionWorkerError.invalidPayload
            }
            let revision = Int64(try positiveRevision(v.membershipRevision))
            return MembershipInfo(roomID: roomID, targetUserID: viewerUserID, actionIsAdd: true, revision: revision)

        case .membershipChanged(let v)?:
            let roomID = try decodeUUID(v.roomID)
            let targetUserID = try decodeUUID(v.targetUserID)
            _ = try decodeUUID(v.ownerUserID)
            if v.hasActorUserID { _ = try decodeUUID(v.actorUserID) }
            guard RealtimeWirePrimitivesCodec.decode(capacityClass: v.capacityClass) != nil,
                  let action = RealtimeWirePrimitivesCodec.decode(membershipAction: v.action)
            else {
                throw UserProjectionWorkerError.invalidPayload
            }
            let revision = Int64(try positiveRevision(v.membershipRevision))
            return MembershipInfo(roomID: roomID, targetUserID: targetUserID, actionIsAdd: action == .add, revision: revision)

        case .ownershipTransferred(let v)?:
            let roomID = try decodeUUID(v.roomID)
            _ = try decodeUUID(v.actorUserID)
            _ = try decodeUUID(v.previousOwnerUserID)
            _ = try decodeUUID(v.ownerUserID)
            guard RealtimeWirePrimitivesCodec.decode(capacityClass: v.capacityClass) != nil else {
                throw UserProjectionWorkerError.invalidPayload
            }
            let revision = Int64(try positiveRevision(v.membershipRevision))
            // A transfer changes roles, not a recipient's membership grant.
            return MembershipInfo(roomID: roomID, targetUserID: nil, actionIsAdd: true, revision: revision)

        case .groupDissolved(let v)?:
            let roomID = try decodeUUID(v.roomID)
            if v.hasActorUserID { _ = try decodeUUID(v.actorUserID) }
            if v.hasPreviousOwnerUserID { _ = try decodeUUID(v.previousOwnerUserID) }
            _ = try decodeUUID(v.ownerUserID)
            guard RealtimeWirePrimitivesCodec.decode(capacityClass: v.capacityClass) != nil else {
                throw UserProjectionWorkerError.invalidPayload
            }
            let revision = Int64(try positiveRevision(v.membershipRevision))
            return MembershipInfo(roomID: roomID, targetUserID: viewerUserID, actionIsAdd: false, revision: revision)

        default:
            throw UserProjectionWorkerError.invalidPayload
        }
    }

    private func replace(
        key: SnapshotProjectionKey,
        record: ClientLikeRecord,
        payload: Data,
        scopeRoomID: UUID?,
        viewerIsMember: Bool?,
        sourceEventID: UUID? = nil,
        userID: UUID,
        createdAt: PersistenceTimestamp,
        sql: any SQLDatabase
    ) async throws {
        guard let sequence = Int64(exactly: record.sequence),
              !payload.isEmpty,
              let source = sourceEventID ?? UUID(uuidString: record.sourceEventID.rawValue)
        else {
            throw UserProjectionWorkerError.invalidPayload
        }
        try await sql.raw("""
            UPDATE \(unsafeRaw: table("user_projection_versions"))
            SET valid_to_sequence = \(bind: sequence)
            WHERE user_id = \(bind: userID) AND projection_kind = \(bind: key.projectionKind)
              AND entity_key = \(bind: key.entityKey) AND valid_to_sequence IS NULL
            """).run()
        try await sql.raw("""
            INSERT INTO \(unsafeRaw: table("user_projection_versions"))
                (user_id, projection_kind, entity_key, scope_room_id, valid_from_sequence,
                 valid_to_sequence, source_event_id, payload, created_at, viewer_is_member)
            VALUES (\(bind: userID), \(bind: key.projectionKind), \(bind: key.entityKey), \(bind: scopeRoomID),
                    \(bind: sequence), NULL, \(bind: source),
                    \(bind: payload), \(bind: createdAt), \(bind: viewerIsMember))
            """).run()
    }

    private func remove(
        key: SnapshotProjectionKey,
        at sequence: UInt64,
        userID: UUID,
        sql: any SQLDatabase
    ) async throws {
        guard let sequence = Int64(exactly: sequence) else {
            throw UserProjectionWorkerError.invalidPayload
        }
        try await sql.raw("""
            UPDATE \(unsafeRaw: table("user_projection_versions"))
            SET valid_to_sequence = \(bind: sequence)
            WHERE user_id = \(bind: userID) AND projection_kind = \(bind: key.projectionKind)
              AND entity_key = \(bind: key.entityKey) AND valid_to_sequence IS NULL
            """).run()
    }

    private func removeRoomScope(
        roomID: UUID,
        at sequence: UInt64,
        userID: UUID,
        sql: any SQLDatabase
    ) async throws {
        guard let sequence = Int64(exactly: sequence) else {
            throw UserProjectionWorkerError.invalidPayload
        }
        try await sql.raw("""
            UPDATE \(unsafeRaw: table("user_projection_versions"))
            SET valid_to_sequence = \(bind: sequence)
            WHERE user_id = \(bind: userID) AND scope_room_id = \(bind: roomID)
              AND valid_to_sequence IS NULL
            """).run()
    }

    private func currentPayloadIfPresent(
        key: SnapshotProjectionKey,
        userID: UUID,
        sql: any SQLDatabase
    ) async throws -> (wire: IMPersonalSyncPayload, sourceEventID: UUID)? {
        guard let row = try await sql.raw("""
            SELECT version.payload,
                   version.source_event_id
            FROM \(unsafeRaw: table("user_projection_versions")) AS version
            WHERE version.user_id = \(bind: userID)
              AND version.projection_kind = \(bind: key.projectionKind)
              AND version.entity_key = \(bind: key.entityKey)
              AND version.valid_to_sequence IS NULL
            """).first(decoding: ProjectionPayloadRow.self) else { return nil }
        guard !row.payload.isEmpty,
              let wire = try? IMPersonalSyncPayload(serializedBytes: row.payload),
              wire.unknownFields.data.isEmpty,
              !wire.isOutboxOnlyCandidate
        else {
            throw UserProjectionWorkerError.invalidPayload
        }
        return (wire, row.sourceEventID)
    }

    fileprivate func decodeAccountRoomHead(_ data: Data) throws -> (head: AccountRoomHead, deterministic: Data) {
        guard !data.isEmpty,
              let wire = try? IMPersonalSyncPayload(serializedBytes: data),
              wire.unknownFields.data.isEmpty,
              case .roomHead(let v)? = wire.kind,
              let roomID = try? RoomID(wireBytes: v.roomID),
              (!v.hasMessageID || (try? UUID(wireBytes: v.messageID)) != nil),
              (!v.hasSenderUserID || (try? UUID(wireBytes: v.senderUserID)) != nil),
              let head = try? AccountRoomHead(
                  roomID: roomID,
                  roomSequence: v.roomSequence,
                  membershipRevision: v.membershipRevision
              ),
              let deterministic = try? wire.serializedDeterministicData()
        else {
            throw UserProjectionWorkerError.invalidPayload
        }
        return (head, deterministic)
    }

    private func snapshotKey(for wire: IMPersonalSyncPayload, sourceEventID: EventID) throws -> SnapshotProjectionKey {
        do {
            return try wire.snapshotProjectionKey(sourceEventID: sourceEventID)
        } catch let error as SnapshotProjectionV3Error {
            throw error
        } catch {
            throw UserProjectionWorkerError.invalidPayload
        }
    }

    private func decodeUUID(_ bytes: Data) throws -> UUID {
        guard let value = try? UUID(wireBytes: bytes) else {
            throw UserProjectionWorkerError.invalidPayload
        }
        return value
    }

    private func positiveRevision(_ value: UInt64) throws -> UInt64 {
        guard value > 0, value <= UInt64(Int64.max) else {
            throw UserProjectionWorkerError.invalidPayload
        }
        return value
    }

    private func serializePayload(_ wire: IMPersonalSyncPayload) throws -> Data {
        guard let data = try? wire.serializedDeterministicData(), !data.isEmpty else {
            throw UserProjectionWorkerError.invalidPayload
        }
        return data
    }

    private func table(_ name: String) -> String { "\(schema).\(name)" }
}

public enum UserProjectionWorkerError: Error, Equatable, Sendable { case corruptPersistence, invalidPayload }
private struct ProjectionApplyFailure: Error, Sendable {
    let userID: UUID
    let expectedCheckpoint: Int64
    let failedSequence: Int64
    let sourceEventID: UUID
    let code: String
}
private struct ProjectionFailureCountRow: Decodable {
    let failureCount: Int64
    enum CodingKeys: String, CodingKey { case failureCount = "failure_count" }
}
private struct ClientLikeRecord { let sequence: UInt64; let sourceEventID: EventID; let projectionKind: String; let payload: Data }
private struct ProjectionCheckpointRow: Decodable {
    let userID: UUID; let projectedSequence: Int64; let readyRevision: Int64
    enum CodingKeys: String, CodingKey { case userID = "user_id", projectedSequence = "projected_sequence", readyRevision = "ready_revision" }
}
private struct ProjectionSyncRow: Decodable {
    let sequence: Int64
    let sourceEventID: UUID
    let projectionKind: String
    let payload: Data?
    let createdAt: PersistenceTimestamp

    enum CodingKeys: String, CodingKey {
        case sequence = "user_sync_sequence"
        case sourceEventID = "source_event_id"
        case projectionKind = "projection_kind"
        case payload
        case createdAt = "created_at"
    }
}

private struct ProjectionPayloadRow: Decodable {
    let payload: Data; let sourceEventID: UUID
    enum CodingKeys: String, CodingKey { case payload, sourceEventID = "source_event_id" }
}

private struct ProjectionRoomRevocationRow: Decodable { let revoked: Bool }

extension PostgresUserProjectionWorker {
    /// Control records split runs. Every accepted intermediate version remains
    /// addressable at its original account sequence, including snapshot cuts.
    private func applyRoomHeads(_ rows: [ProjectionSyncRow], checkpoint: ProjectionCheckpointRow, sql: any SQLDatabase) async throws {
        struct Head {
            let row: ProjectionSyncRow
            let value: AccountRoomHead
            let key: String
            let payload: Data
        }
        var heads: [Head] = []
        for row in rows {
            do {
                guard let rawPayload = row.payload else { throw UserProjectionWorkerError.invalidPayload }
                let (value, deterministic) = try decodeAccountRoomHead(rawPayload)
                let key = try SnapshotProjectionKey(projectionKind: "room_head", entityKey: value.roomID.rawValue)
                heads.append(.init(row: row, value: value, key: key.entityKey, payload: deterministic))
            } catch {
                throw ProjectionApplyFailure(userID: checkpoint.userID, expectedCheckpoint: checkpoint.projectedSequence,
                    failedSequence: row.sequence, sourceEventID: row.sourceEventID, code: "invalid_payload")
            }
        }
        var requested: SQLQueryString = ""
        for (index, head) in heads.enumerated() {
            if index > 0 { requested += "," }
            requested += "(\(bind: head.key)::text,\(bind: try head.value.roomID.requireUUID())::uuid)"
        }
        let states = try await sql.raw("""
            WITH requested(entity_key,room_id) AS (VALUES \(requested))
            SELECT DISTINCT requested.entity_key,version.payload,
                EXISTS(SELECT 1 FROM \(unsafeRaw: table("user_projection_versions")) membership
                    WHERE membership.user_id=\(bind: checkpoint.userID) AND membership.projection_kind='room'
                      AND membership.scope_room_id=requested.room_id AND membership.valid_to_sequence IS NULL
                      AND membership.viewer_is_member=FALSE) AS revoked
            FROM requested LEFT JOIN \(unsafeRaw: table("user_projection_versions")) version
              ON version.user_id=\(bind: checkpoint.userID) AND version.projection_kind='room_head'
             AND version.entity_key=requested.entity_key AND version.valid_to_sequence IS NULL
            """).all(decoding: SnapshotHeadState.self)
        var current: [String: AccountRoomHead] = [:]
        let revoked = Set(states.filter(\.revoked).map(\.entity_key))
        for state in states {
            if let data = state.payload {
                current[state.entity_key] = try decodeAccountRoomHead(data).head
            }
        }
        struct Version {
            let head: Head
            var through: Int64?
        }
        var versions: [Version] = [], lastIndex: [String: Int] = [:], firstSequence: [String: Int64] = [:]
        for head in heads {
            try Task.checkCancellation()
            if revoked.contains(head.key) { continue }
            if let prior = current[head.key] {
                if head.value.roomSequence < prior.roomSequence { continue }
                if head.value.roomSequence == prior.roomSequence && head.value == prior { continue }
                guard head.value.roomSequence > prior.roomSequence,
                      head.value.membershipRevision >= prior.membershipRevision else {
                    throw ProjectionApplyFailure(userID: checkpoint.userID, expectedCheckpoint: checkpoint.projectedSequence,
                        failedSequence: head.row.sequence, sourceEventID: head.row.sourceEventID, code: "invalid_payload")
                }
            }
            current[head.key] = head.value
            if let last = lastIndex[head.key] { versions[last].through = head.row.sequence }
            else { firstSequence[head.key] = head.row.sequence }
            lastIndex[head.key] = versions.count; versions.append(.init(head: head))
        }
        guard !versions.isEmpty else { return }
        var closing: SQLQueryString = ""
        for (index, item) in firstSequence.sorted(by: { $0.key < $1.key }).enumerated() {
            if index > 0 { closing += "," }
            closing += "(\(bind: item.key)::text,\(bind: item.value)::bigint)"
        }
        try await sql.raw("""
            UPDATE \(unsafeRaw: table("user_projection_versions")) version SET valid_to_sequence=closing.sequence
            FROM (VALUES \(closing)) closing(entity_key,sequence)
            WHERE version.user_id=\(bind: checkpoint.userID) AND version.projection_kind='room_head'
              AND version.entity_key=closing.entity_key AND version.valid_to_sequence IS NULL
            """).run()
        var inserted: SQLQueryString = ""
        for (index, version) in versions.enumerated() {
            if index > 0 { inserted += "," }
            let head = version.head
            inserted += """
                (\(bind: checkpoint.userID),'room_head',\(bind: head.key),\(bind: try head.value.roomID.requireUUID()),
                 \(bind: head.row.sequence),\(bind: version.through),\(bind: head.row.sourceEventID),
                 \(bind: head.payload),\(bind: head.row.createdAt),NULL)
                """
        }
        try await sql.raw("""
            INSERT INTO \(unsafeRaw: table("user_projection_versions"))
                (user_id,projection_kind,entity_key,scope_room_id,valid_from_sequence,valid_to_sequence,source_event_id,payload,created_at,viewer_is_member)
            VALUES \(inserted)
            """).run()
    }
}
private struct SnapshotHeadState: Decodable { let entity_key: String; let payload: Data?; let revoked: Bool }
