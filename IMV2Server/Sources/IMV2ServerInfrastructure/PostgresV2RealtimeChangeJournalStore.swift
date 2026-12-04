import Foundation
import FluentKit
import SQLKit
import IMV2ServerContracts
import IMV2ActorContracts

/// Partition fencing and the journal counter are locked before reading committed
/// outbox rows. No sequence is allocated until its source is visible here.
public struct PostgresV2RealtimeChangeJournalStore: V2RealtimeJournalProjectionStore, V2RealtimeJournalUserSnapshotStore, V2RealtimeJournalPublisherLeaseReading, V2RealtimeRoomHeadAntiEntropyStore {
    private let database: any Database
    private let schema: String
    public init(database: any Database, schema: String = "im_v2") throws {
        guard schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
            throw V2RealtimeJournalError.invalidInput
        }
        self.database = database; self.schema = schema
    }

    public func currentPublisherLease(partitionID: Int) async throws -> V2RealtimePartitionLease? {
        try validate(partitionID: partitionID, after: 0, limit: 1)
        struct Current: Decodable {
            let partition_id: Int
            let host_id: String
            let service_id: String
            let process_incarnation: UUID
            let lease_epoch: Int64
            let lease_token: UUID
            let remaining_seconds: Double
        }
        guard let row = try await sqlDatabase(database).raw("""
            WITH observed AS MATERIALIZED(SELECT clock_timestamp() AS now)
            SELECT l.partition_id,l.host_id,l.service_id,l.process_incarnation,l.lease_epoch,l.lease_token,
                   extract(epoch FROM l.expires_at-observed.now)::double precision AS remaining_seconds
            FROM \(unsafeRaw: schema).realtime_journal_publisher_leases l CROSS JOIN observed
            WHERE l.partition_id=\(bind: partitionID) AND l.lease_epoch>0 AND l.expires_at>observed.now
            """).first(decoding: Current.self) else { return nil }
        guard row.remaining_seconds.isFinite, row.remaining_seconds>0, row.lease_epoch>0 else {
            throw V2RealtimeJournalError.corruptPersistenceState
        }
        return .init(partitionID: row.partition_id,
            identity: .init(nodeID: row.host_id,serviceID: row.service_id,incarnationID: row.process_incarnation),
            epoch: row.lease_epoch,token: row.lease_token,remainingLeaseSeconds: row.remaining_seconds)
    }

    public struct SourceProof: Sendable {
        public let identity: V2RealtimeJournalSourceIdentity
        public let lease: V2RealtimePartitionLease
        public let cut: V2RealtimeJournalPartitionCut
    }

    /// One statement snapshot covers identity, publisher generation and cuts.
    /// No user/device state, JSON tree, explicit transaction or row lock.
    public func sourceProofs(partitionIDs: [Int]) async throws -> [SourceProof] {
        guard partitionIDs.count <= 256, partitionIDs.allSatisfy({ (0..<256).contains($0) }) else {
            throw V2RealtimeJournalError.invalidInput
        }
        guard !partitionIDs.isEmpty else { return [] }
        struct Row: Decodable {
            let source_id: UUID
            let database_incarnation: UUID
            let partition_id: Int
            let published_through: Int64
            let trimmed_through: Int64
            let host_id: String
            let service_id: String
            let process_incarnation: UUID
            let lease_epoch: Int64
            let lease_token: UUID
            let remaining_seconds: Double
        }
        let rows = try await sqlDatabase(database).raw("""
            WITH observed AS MATERIALIZED(SELECT clock_timestamp() AS now)
            SELECT i.source_id,i.database_incarnation,p.partition_id,p.published_through,p.trimmed_through,
                   l.host_id,l.service_id,l.process_incarnation,l.lease_epoch,l.lease_token,
                   extract(epoch FROM l.expires_at-observed.now)::double precision AS remaining_seconds
            FROM \(unsafeRaw: schema).realtime_journal_source_identity i
            CROSS JOIN observed
            JOIN \(unsafeRaw: schema).realtime_journal_partitions p ON p.partition_id=ANY(\(bind: partitionIDs)::integer[])
            JOIN \(unsafeRaw: schema).realtime_journal_publisher_leases l ON l.partition_id=p.partition_id
            WHERE i.singleton AND l.lease_epoch>0 AND l.expires_at>observed.now
            """).all(decoding: Row.self)
        return try rows.map { row in
            guard row.remaining_seconds.isFinite, row.remaining_seconds > 0,
                  row.published_through >= 0, row.trimmed_through >= 0,
                  row.trimmed_through <= row.published_through else {
                throw V2RealtimeJournalError.corruptPersistenceState
            }
            return .init(identity: .init(sourceID: row.source_id, databaseIncarnation: row.database_incarnation),
                lease: .init(partitionID: row.partition_id,
                    identity: .init(nodeID: row.host_id, serviceID: row.service_id, incarnationID: row.process_incarnation),
                    epoch: row.lease_epoch, token: row.lease_token, remainingLeaseSeconds: row.remaining_seconds),
                cut: .init(partitionID: row.partition_id, publishedThrough: row.published_through, trimmedThrough: row.trimmed_through))
        }
    }

    public func roomHeadSnapshot(roomIDs: [UUID], partitionID: Int) async throws -> V2RealtimeRoomHeadSnapshot {
        guard roomIDs.count <= 256, (0..<256).contains(partitionID),
              roomIDs.allSatisfy({ V2RealtimeTopicKey(kind: .roomEvents, id: $0.uuidString.lowercased()).partitionID() == partitionID }) else {
            throw V2RealtimeJournalError.invalidInput
        }
        // Reuse the authoritative RR read without any viewer/device lookup.
        let snapshot = try await projectionSnapshot(roomIDs: roomIDs, viewerKeys: [], partitionIDs: [partitionID])
        guard let cut = snapshot.cuts.first, snapshot.cuts.count == 1,
              Set(snapshot.rooms.map(\.roomID)) == Set(roomIDs) else { throw V2RealtimeJournalError.corruptPersistenceState }
        return .init(identity: snapshot.identity, partitionID: partitionID, cut: cut, rooms: snapshot.rooms)
    }

    public func sourceIdentity() async throws -> V2RealtimeJournalSourceIdentity {
        guard let row = try await sqlDatabase(database).raw("""
            SELECT jsonb_build_object('sourceID',source_id,'databaseIncarnation',database_incarnation)::text AS payload
            FROM \(unsafeRaw: schema).realtime_journal_source_identity WHERE singleton
            """).first(decoding: Payload.self) else { throw V2RealtimeJournalError.corruptPersistenceState }
        return try JSONDecoder().decode(V2RealtimeJournalSourceIdentity.self, from: Data(row.payload.utf8))
    }

    public func projectionSnapshot(roomIDs: [UUID], viewerKeys: [V2RealtimeJournalViewerKey], partitionIDs: [Int],
                                   minimumPublishedThrough: [Int: Int64] = [:]) async throws -> V2RealtimeJournalProjectionSnapshot {
        guard roomIDs.count <= 256, viewerKeys.count <= 4096, partitionIDs.count <= 256,
              partitionIDs.allSatisfy({ (0..<256).contains($0) }),
              minimumPublishedThrough.allSatisfy({ partitionIDs.contains($0.key) && $0.value >= 0 }),
              viewerKeys.allSatisfy({ roomIDs.contains($0.roomID) }) else { throw V2RealtimeJournalError.invalidInput }
        let roomJSON = String(decoding: try JSONEncoder().encode(Array(Set(roomIDs))), as: UTF8.self)
        let viewerJSON = String(decoding: try JSONEncoder().encode(Array(Set(viewerKeys))), as: UTF8.self)
        let partitionJSON = String(decoding: try JSONEncoder().encode(Array(Set(partitionIDs))), as: UTF8.self)
        // This is a read-only transaction. Set its isolation before any SELECT;
        // the generic write retry helper may itself SELECT clock/timeout state.
        return try await database.transaction { db in
            let sql = try sqlDatabase(db)
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY").run()
            try await sql.raw("SET LOCAL statement_timeout = '5000ms'").run()
            guard let row = try await sql.raw("""
                WITH requested_rooms AS (
                    SELECT value::uuid AS room_id FROM jsonb_array_elements_text(\(bind: roomJSON)::jsonb)
                ), requested_viewers AS (
                    SELECT "roomID" AS room_id,"userID" AS user_id
                    FROM jsonb_to_recordset(\(bind: viewerJSON)::jsonb) AS v("roomID" uuid,"userID" uuid)
                ), room_state AS (
                    SELECT q.room_id,coalesce(r.room_sequence,0) AS room_sequence,
                           coalesce(r.owner_epoch,0) AS owner_epoch,r.membership_revision,r.frozen_at,
                           r.room_id IS NOT NULL AS is_present,coalesce(v.version,0) AS control_version
                    FROM requested_rooms q LEFT JOIN \(unsafeRaw: schema).rooms r USING(room_id)
                    LEFT JOIN \(unsafeRaw: schema).realtime_control_versions v
                        ON v.topic_kind='roomEvents' AND v.topic_id=q.room_id::text
                )
                SELECT jsonb_build_object(
                    'identity',jsonb_build_object('sourceID',i.source_id,'databaseIncarnation',i.database_incarnation),
                    'cuts',coalesce((SELECT jsonb_agg(jsonb_build_object(
                        'partitionID',p.partition_id,'publishedThrough',p.published_through,'trimmedThrough',p.trimmed_through)
                        ORDER BY p.partition_id)
                        FROM \(unsafeRaw: schema).realtime_journal_partitions p
                        WHERE p.partition_id IN(SELECT value::integer FROM jsonb_array_elements_text(\(bind: partitionJSON)::jsonb))),'[]'::jsonb),
                    'rooms',coalesce((SELECT jsonb_agg(jsonb_build_object(
                        'roomID',room_id,'roomSequence',room_sequence,'ownerEpoch',owner_epoch,
                        'roomControlVersion',control_version,'frozen',frozen_at IS NOT NULL,'exists',is_present) ORDER BY room_id)
                        FROM room_state),'[]'::jsonb),
                    'viewers',coalesce((SELECT jsonb_agg(jsonb_build_object(
                        'roomID',q.room_id,'userID',q.user_id,
                        'active',coalesce(m.joined_revision<=r.membership_revision
                            AND(m.left_revision IS NULL OR m.left_revision>r.membership_revision),false),
                        'joinedRevision',m.joined_revision,'role',m.role,
                        'roomControlVersion',coalesce(r.control_version,0)) ORDER BY q.room_id,q.user_id)
                        FROM requested_viewers q LEFT JOIN room_state r USING(room_id)
                        LEFT JOIN \(unsafeRaw: schema).room_memberships m ON m.room_id=q.room_id AND m.user_id=q.user_id),'[]'::jsonb)
                )::text AS payload
                FROM \(unsafeRaw: schema).realtime_journal_source_identity i WHERE singleton
                """).first(decoding: Payload.self) else { throw V2RealtimeJournalError.corruptPersistenceState }
            let result = try JSONDecoder().decode(V2RealtimeJournalProjectionSnapshot.self, from: Data(row.payload.utf8))
            guard result.cuts.count == Set(partitionIDs).count,
                  minimumPublishedThrough.allSatisfy({ minimum in
                      result.cuts.contains { $0.partitionID == minimum.key && $0.publishedThrough >= minimum.value }
                  }) else { throw V2RealtimeJournalError.corruptPersistenceState }
            return result
        }
    }

    public func userSnapshot(userIDs: [UUID], deviceIDs: [V2RealtimeJournalDeviceKey], partitionIDs: [Int],
                             minimumPublishedThrough: [Int: Int64] = [:]) async throws -> V2RealtimeJournalUserSnapshot {
        guard userIDs.count <= 256, deviceIDs.count <= 4096, partitionIDs.count <= 256,
              partitionIDs.allSatisfy({ (0..<256).contains($0) }),
              deviceIDs.allSatisfy({ userIDs.contains($0.userID) }),
              minimumPublishedThrough.allSatisfy({ partitionIDs.contains($0.key) && $0.value >= 0 }) else {
            throw V2RealtimeJournalError.invalidInput
        }
        let users = Array(Set(userIDs)).sorted { $0.uuidString < $1.uuidString }
        let devices = Array(Set(deviceIDs))
        let userJSON = String(decoding: try JSONEncoder().encode(users), as: UTF8.self)
        let deviceJSON = String(decoding: try JSONEncoder().encode(devices), as: UTF8.self)
        let partitionJSON = String(decoding: try JSONEncoder().encode(Array(Set(partitionIDs))), as: UTF8.self)
        return try await database.transaction { db in
            let sql = try sqlDatabase(db)
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY").run()
            try await sql.raw("SET LOCAL statement_timeout = '5000ms'").run()
            guard let row = try await sql.raw("""
                WITH requested_users AS (
                    SELECT value::uuid AS user_id FROM jsonb_array_elements_text(\(bind: userJSON)::jsonb)
                ), requested_devices AS (
                    SELECT "userID" AS user_id,"deviceID" AS device_id
                    FROM jsonb_to_recordset(\(bind: deviceJSON)::jsonb) d("userID" uuid,"deviceID" uuid)
                ), observed AS MATERIALIZED (SELECT clock_timestamp() AS now)
                SELECT jsonb_build_object(
                    'identity',jsonb_build_object('sourceID',i.source_id,'databaseIncarnation',i.database_incarnation),
                    'observedAt',extract(epoch FROM observed.now),
                    'requestedUserIDs',\(bind: userJSON)::jsonb,'requestedDeviceKeys',\(bind: deviceJSON)::jsonb,
                    'cuts',coalesce((SELECT jsonb_agg(jsonb_build_object('partitionID',p.partition_id,
                        'publishedThrough',p.published_through,'trimmedThrough',p.trimmed_through) ORDER BY p.partition_id)
                        FROM \(unsafeRaw: schema).realtime_journal_partitions p WHERE p.partition_id IN(
                            SELECT value::integer FROM jsonb_array_elements_text(\(bind: partitionJSON)::jsonb))),'[]'::jsonb),
                    'users',coalesce((SELECT jsonb_agg(jsonb_build_object('userID',q.user_id,
                        'controlVersion',coalesce(v.version,0),
                        'membershipDiscoveryVersion',coalesce(v.membership_discovery_version,0),
                        'sessionControlVersion',coalesce(v.session_control_version,0)) ORDER BY q.user_id)
                        FROM requested_users q LEFT JOIN \(unsafeRaw: schema).realtime_control_versions v
                          ON v.topic_kind='userSync' AND v.topic_id=q.user_id::text),'[]'::jsonb),
                    'devices',coalesce((SELECT jsonb_agg(jsonb_build_object('userID',q.user_id,'deviceID',q.device_id,
                        'latestChangeVersion',coalesce(v.latest_change_version,0)) ORDER BY q.user_id,q.device_id)
                        FROM requested_devices q
                        LEFT JOIN \(unsafeRaw: schema).realtime_device_control_versions v
                          ON v.user_id=q.user_id AND v.device_id=q.device_id),'[]'::jsonb)
                )::text AS payload FROM \(unsafeRaw: schema).realtime_journal_source_identity i CROSS JOIN observed
                WHERE i.singleton
                """).first(decoding: Payload.self) else { throw V2RealtimeJournalError.corruptPersistenceState }
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
            let snapshot = try decoder.decode(V2RealtimeJournalUserSnapshot.self, from: Data(row.payload.utf8))
            guard Set(snapshot.requestedUserIDs) == Set(users), snapshot.users.count == users.count,
                  Set(snapshot.users.map(\.userID)) == Set(users), snapshot.devices.count == devices.count,
                  Set(snapshot.devices.map { V2RealtimeJournalDeviceKey(userID: $0.userID, deviceID: $0.deviceID) }) == Set(devices),
                  snapshot.cuts.count == Set(partitionIDs).count,
                  minimumPublishedThrough.allSatisfy({ minimum in snapshot.cuts.contains {
                      $0.partitionID == minimum.key && $0.publishedThrough >= minimum.value
                  } }) else { throw V2RealtimeJournalError.corruptPersistenceState }
            return snapshot
        }
    }

    private var publisherLeases: PostgresV2RealtimePartitionLeaseStore {
        get throws { try PostgresV2RealtimePartitionLeaseStore(database: database, schema: schema, table: .publisher) }
    }
    public func claim(partitionIDs: [Int], identity: V2GatewayRealtimeIdentity, token: UUID,
                      leaseDuration: TimeInterval) async throws -> [V2RealtimePartitionLease] {
        try await publisherLeases.claim(partitionIDs: partitionIDs, identity: identity, token: token, leaseDuration: leaseDuration)
    }
    public func renew(_ leases: [V2RealtimePartitionLease], leaseDuration: TimeInterval) async throws -> [V2RealtimePartitionLease] {
        try await publisherLeases.renew(leases, leaseDuration: leaseDuration)
    }
    public func confirm(_ leases: [V2RealtimePartitionLease]) async throws -> [V2RealtimePartitionLease] {
        try await publisherLeases.confirm(leases)
    }
    public func release(_ leases: [V2RealtimePartitionLease]) async throws {
        try await publisherLeases.release(leases)
    }

    public func pendingPartitions(partitionIDs: [Int], limit: Int) async throws -> [Int] {
        guard partitionIDs.count <= 256, partitionIDs.allSatisfy({ (0..<256).contains($0) }),
              (1...256).contains(limit) else { throw V2RealtimeJournalError.invalidInput }
        guard !partitionIDs.isEmpty else { return [] }
        let ids = String(decoding: try JSONEncoder().encode(Array(Set(partitionIDs)).sorted()), as: UTF8.self)
        struct Pending: Decodable { let partition_id: Int }
        return try await sqlDatabase(database).raw("""
            SELECT DISTINCT partition_id FROM \(unsafeRaw: schema).realtime_change_outbox
            WHERE partition_id IN (SELECT value::integer FROM jsonb_array_elements_text(\(bind: ids)::jsonb))
            ORDER BY partition_id LIMIT \(bind: limit)
            """).all(decoding: Pending.self).map(\.partition_id)
    }

    public func publishPending(lease: V2RealtimePartitionLease, limit: Int) async throws -> V2RealtimeJournalBatch {
        try validate(partitionID: lease.partitionID, after: 0, limit: limit)
        return try await transaction { db in
            let sql = try sqlDatabase(db)
            try await fence(sql, lease: lease)
            // Serialize allocators without blocking the KEY SHARE locks held
            // by uncommitted source inserts' partition foreign keys. UPDATE
            // would wait on those invisible sources and defeat committed replay.
            _ = try await sql.raw("""
                SELECT partition_id FROM \(unsafeRaw: schema).realtime_journal_partitions
                WHERE partition_id=\(bind: lease.partitionID) FOR NO KEY UPDATE
                """).all()
            let invalid = try await sql.raw("""
                SELECT source_event_id FROM \(unsafeRaw: schema).realtime_change_outbox
                WHERE partition_id=\(bind: lease.partitionID) AND
                    (CASE WHEN topic_kind='roomEvents' THEN room_control_version
                          WHEN topic_kind='userSync' THEN user_control_version END IS NULL OR
                     CASE WHEN topic_kind='roomEvents' THEN room_control_version
                          WHEN topic_kind='userSync' THEN user_control_version END <= 0)
                LIMIT 1
                """).all()
            guard invalid.isEmpty else { throw V2RealtimeJournalError.corruptPersistenceState }
            try await sql.raw("""
                DELETE FROM \(unsafeRaw: schema).realtime_change_outbox o
                WHERE o.source_event_id IN (
                    SELECT duplicate.source_event_id FROM \(unsafeRaw: schema).realtime_change_outbox duplicate
                    JOIN \(unsafeRaw: schema).realtime_control_publication_floors f
                      ON f.topic_kind=duplicate.topic_kind AND f.topic_id=duplicate.topic_id
                    WHERE duplicate.partition_id=\(bind: lease.partitionID)
                      AND CASE WHEN duplicate.topic_kind='roomEvents' THEN duplicate.room_control_version
                               ELSE duplicate.user_control_version END <= f.published_version
                    ORDER BY duplicate.created_at,duplicate.source_event_id LIMIT \(bind: limit))
                """).run()
            let selected = try await sql.raw("""
                WITH picked AS (
                    SELECT o.*,(SELECT min(age.created_at) FROM \(unsafeRaw: schema).realtime_change_outbox age
                                   WHERE age.topic_kind=o.topic_kind AND age.topic_id=o.topic_id) AS topic_created_at,
                           CASE WHEN o.topic_kind='roomEvents'  THEN o.room_control_version
                                    ELSE o.user_control_version END AS control_version
                    FROM \(unsafeRaw: schema).realtime_change_outbox o
                    LEFT JOIN \(unsafeRaw: schema).realtime_control_publication_floors f
                      ON f.topic_kind=o.topic_kind AND f.topic_id=o.topic_id
                    WHERE o.partition_id=\(bind: lease.partitionID)
                      AND CASE WHEN o.topic_kind='roomEvents' THEN o.room_control_version ELSE o.user_control_version END>coalesce(f.published_version,0)
                    ORDER BY topic_created_at,topic_kind,topic_id,control_version LIMIT \(bind: limit)
                )
                SELECT p.topic_kind FROM picked p
                LEFT JOIN \(unsafeRaw: schema).realtime_control_publication_floors f
                  ON f.topic_kind=p.topic_kind AND f.topic_id=p.topic_id
                GROUP BY p.topic_kind,p.topic_id,f.published_version
                HAVING min(p.control_version)<>coalesce(f.published_version,0)+1
                    OR max(p.control_version)-min(p.control_version)+1<>count(*)
                    OR count(DISTINCT p.control_version)<>count(*)
                """).all()
            guard selected.isEmpty else { throw V2RealtimeJournalError.corruptPersistenceState }
            let previous = try await read(sql, partitionID: lease.partitionID, after: 0, limit: 1)
            try await sql.raw("""
                WITH picked AS MATERIALIZED (
                    SELECT o.*,(SELECT min(age.created_at) FROM \(unsafeRaw: schema).realtime_change_outbox age
                                   WHERE age.topic_kind=o.topic_kind AND age.topic_id=o.topic_id) AS topic_created_at
                    FROM \(unsafeRaw: schema).realtime_change_outbox o
                    WHERE partition_id=\(bind: lease.partitionID) AND
                        CASE WHEN o.topic_kind='roomEvents' THEN o.room_control_version ELSE o.user_control_version END > coalesce((
                            SELECT published_version FROM \(unsafeRaw: schema).realtime_control_publication_floors f
                            WHERE f.topic_kind=o.topic_kind AND f.topic_id=o.topic_id),0)
                    ORDER BY topic_created_at,topic_kind,topic_id,
                        CASE WHEN o.topic_kind='roomEvents' THEN o.room_control_version ELSE o.user_control_version END
                    LIMIT \(bind: limit) FOR UPDATE
                ), numbered AS (
                    SELECT *,row_number() OVER(ORDER BY topic_created_at,topic_kind,topic_id,
                        CASE WHEN topic_kind='roomEvents' THEN room_control_version ELSE user_control_version END) AS journal_ordinal FROM picked
                ), appended AS (
                    INSERT INTO \(unsafeRaw: schema).realtime_change_journal
                    (partition_id,sequence,source_event_id,topic_kind,topic_id,change_kind,room_sequence,room_control_version,user_control_version,device_id,owner_epoch,membership_room_id)
                    SELECT partition_id,\(bind: previous.publishedThrough)+journal_ordinal,source_event_id,
                           topic_kind,topic_id,change_kind,room_sequence,room_control_version,user_control_version,device_id,owner_epoch,membership_room_id
                    FROM numbered RETURNING source_event_id,partition_id,sequence
                ), floors AS (
                    INSERT INTO \(unsafeRaw: schema).realtime_control_publication_floors(topic_kind,topic_id,published_version)
                    SELECT topic_kind,topic_id,max(CASE WHEN topic_kind='roomEvents' THEN room_control_version ELSE user_control_version END)
                    FROM picked WHERE source_event_id IN(SELECT source_event_id FROM appended) GROUP BY topic_kind,topic_id
                    ON CONFLICT(topic_kind,topic_id) DO UPDATE SET published_version=EXCLUDED.published_version
                    RETURNING topic_kind,topic_id
                ), marked AS (
                    DELETE FROM \(unsafeRaw: schema).realtime_change_outbox
                    WHERE source_event_id IN(SELECT source_event_id FROM appended)
                      AND EXISTS(SELECT 1 FROM floors) RETURNING source_event_id
                )
                UPDATE \(unsafeRaw: schema).realtime_journal_partitions
                SET published_through=published_through+(SELECT count(*) FROM marked)
                WHERE partition_id=\(bind: lease.partitionID)
                """).run()
            let result = try await read(sql, partitionID: lease.partitionID, after: previous.publishedThrough, limit: limit)
            try await fence(sql, lease: lease)
            return result
        }
    }

    public func replay(partitionID: Int, after: Int64, limit: Int) async throws -> V2RealtimeJournalBatch {
        try validate(partitionID: partitionID, after: after, limit: limit)
        return try await read(sqlDatabase(database), partitionID: partitionID, after: after, limit: limit)
    }

    public func trim(lease: V2RealtimePartitionLease, through: Int64) async throws {
        try validate(partitionID: lease.partitionID, after: through, limit: 1)
        try await transaction { db in
            let sql = try sqlDatabase(db)
            try await fence(sql, lease: lease)
            let rows = try await sql.raw("""
                UPDATE \(unsafeRaw: schema).realtime_journal_partitions
                SET trimmed_through=greatest(trimmed_through,\(bind: through))
                WHERE partition_id=\(bind: lease.partitionID) AND published_through>=\(bind: through)
                RETURNING partition_id
                """).all()
            guard rows.count == 1 else { throw V2RealtimeJournalError.invalidInput }
            try await sql.raw("""
                DELETE FROM \(unsafeRaw: schema).realtime_change_journal
                WHERE partition_id=\(bind: lease.partitionID) AND sequence<=\(bind: through)
                """).run()
            try await fence(sql, lease: lease)
        }
    }

    private func fence(_ sql: any SQLDatabase, lease: V2RealtimePartitionLease) async throws {
        // Lock first, then sample the database clock: a queued old publisher
        // cannot append after a successor has claimed the partition.
        _ = try await sql.raw("""
            SELECT partition_id FROM \(unsafeRaw: schema).realtime_journal_publisher_leases
            WHERE partition_id=\(bind: lease.partitionID) FOR UPDATE
            """).all()
        let rows = try await sql.raw("""
            SELECT partition_id FROM \(unsafeRaw: schema).realtime_journal_publisher_leases
            WHERE partition_id=\(bind: lease.partitionID) AND lease_epoch=\(bind: lease.epoch)
              AND lease_token=\(bind: lease.token) AND host_id=\(bind: lease.identity.nodeID)
              AND service_id=\(bind: lease.identity.serviceID)
              AND process_incarnation=\(bind: lease.identity.incarnationID) AND expires_at>clock_timestamp()
            """).all()
        guard rows.count == 1 else { throw V2RealtimeJournalError.authorityLost }
    }

    private func read(_ sql: any SQLDatabase, partitionID: Int, after: Int64, limit: Int) async throws -> V2RealtimeJournalBatch {
        guard let row = try await sql.raw("""
            SELECT jsonb_build_object(
                'partitionID',p.partition_id,'publishedThrough',p.published_through,
                'trimmedThrough',p.trimmed_through,
                'requiresSnapshot',\(bind: after)<p.trimmed_through OR \(bind: after)>p.published_through,
                'entries',coalesce((SELECT jsonb_agg(e.body ORDER BY e.sequence) FROM (
                    SELECT j.sequence,jsonb_build_object(
                        'partitionID',j.partition_id,'sequence',j.sequence,'sourceEventID',j.source_event_id,
                        'topicKind',j.topic_kind,'topicID',j.topic_id,'changeKind',j.change_kind,
                        'ownerEpoch',j.owner_epoch,'roomSequence',j.room_sequence,'roomControlVersion',j.room_control_version,
                        'userControlVersion',j.user_control_version,'deviceID',j.device_id,'membershipRoomID',j.membership_room_id) AS body
                    FROM \(unsafeRaw: schema).realtime_change_journal j
                    WHERE j.partition_id=p.partition_id AND j.sequence>\(bind: after)
                        AND \(bind: after)>=p.trimmed_through AND \(bind: after)<=p.published_through
                    ORDER BY j.sequence LIMIT \(bind: limit)
                ) e),'[]'::jsonb))::text AS payload
            FROM \(unsafeRaw: schema).realtime_journal_partitions p WHERE partition_id=\(bind: partitionID)
            """).first(decoding: Payload.self) else { throw V2RealtimeJournalError.corruptPersistenceState }
        return try JSONDecoder().decode(V2RealtimeJournalBatch.self, from: Data(row.payload.utf8))
    }

    private struct Payload: Decodable { let payload: String }
    private func sqlDatabase(_ db: any Database) throws -> any SQLDatabase {
        guard let sql = db as? any SQLDatabase else { throw V2RealtimeJournalError.corruptPersistenceState }
        return sql
    }
    private func validate(partitionID: Int, after: Int64, limit: Int) throws {
        guard (0..<256).contains(partitionID),after>=0,(1...4096).contains(limit) else { throw V2RealtimeJournalError.invalidInput }
    }
    private func transaction<T: Sendable>(_ body: @escaping @Sendable (any Database) async throws -> T) async throws -> T {
        let deadline = min(V2RoomSQLDeadline.current ?? (ContinuousClock.now + .seconds(5)), ContinuousClock.now + .seconds(5))
        return try await V2RoomSQLDeadline.$current.withValue(deadline) {
            try await v2WithPostgresTransactionRetry(database: database, maximumRetryCount: 0,
                classifyCommitFailure: true, useRoomDeadline: true, body)
        }
    }
}
