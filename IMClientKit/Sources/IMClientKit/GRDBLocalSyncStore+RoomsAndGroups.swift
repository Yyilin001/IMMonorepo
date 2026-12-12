import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf

extension GRDBLocalSyncStore {
    /// 读取房间最新的群公告。
    ///
    /// 它是物化的同步投影，而不是「碰巧创建了该公告的命令」留下的缓存响应。
    ///
    /// - Parameter roomID: 目标房间。
    /// - Returns: 公告投影；不存在时返回 `nil`。
    /// - Throws: 数据库读取失败时抛出。
    public func groupAnnouncement(roomID: RoomID) throws -> ClientGroupAnnouncement? {
        try databasePool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT room_id, body, revision, updated_at FROM group_announcements WHERE room_id = ?",
                arguments: [roomID.rawValue]
            ) else { return nil }
            return try .init(
                roomID: .init(row["room_id"] as String),
                body: row["body"],
                revision: try Self.storageUnsigned(row, column: "revision"),
                updatedAt: .init(timeIntervalSince1970: row["updated_at"] as Double)
            )
        }
    }

    /// A lower bound used to invalidate ephemeral presentation leases after sync or restart.
    public func groupAvatarRevision(roomID: RoomID) throws -> UInt64 {
        try databasePool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT revision FROM group_avatar_invalidations WHERE room_id=?", arguments: [roomID.rawValue]) else { return 0 }
            return UInt64(try Self.effectInteger(row, "revision"))
        }
    }

    public func pinnedMessageIDs(roomID: RoomID) throws -> Set<MessageID> {
        try databasePool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT message_id FROM group_pinned_messages WHERE room_id = ? AND is_pinned = 1",
                arguments: [roomID.rawValue]
            )
            return try Set(rows.map { try MessageID($0["message_id"] as String) })
        }
    }

    public func moderationActions() throws -> [ClientModerationProjection] {
        try databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT source_event_id, room_id, room_sequence, actor_user_id, target_user_id, mute_until, server_created_at FROM moderation_projections ORDER BY server_created_at, source_event_id").map(Self.decodeModerationProjection)
        }
    }

    public func roomControl(roomID: RoomID) throws -> ClientRoomControlProjection? {
        try databasePool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT source_event_id, room_id, room_sequence, actor_user_id, is_frozen, server_created_at FROM room_control_projections WHERE room_id = ?", arguments: [roomID.rawValue]) else { return nil }
            return try Self.decodeRoomControlProjection(row)
        }
    }

    public func roomProfile(roomID: RoomID) throws -> ClientRoomProfileProjection? {
        try databasePool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT source_event_id, room_id, title, owner_user_id, capacity_class, membership_revision, created_at FROM room_profile_projections WHERE room_id = ?", arguments: [roomID.rawValue]) else { return nil }
            return try Self.decodeRoomProfileProjection(row)
        }
    }

    static func applyMembershipAwareRoomProjection(
        _ record: ClientSyncRecord,
        target: ProjectionTableTarget = .live,
        expectedRoomID: RoomID? = nil,
        expectedRoomSequence: UInt64? = nil,
        isRoomEvent: Bool,
        db: Database
    ) throws {
        let variant = try ClientWirePayloadDecoder.decodeGroupLifecycle(record.payload, isRoomEvent: isRoomEvent)
        let roomID: RoomID
        let membershipRevision: Int64
        let isTransfer: Bool
        let isDissolved: Bool
        let affectedUser: UserID?
        let actionRaw: String?
        let snapshotViewer: IMSnapshotViewerMembership?
        do {
            switch variant {
            case .groupCreated(let wire):
                guard record.projectionKind == "room",
                      let rev = Int64(exactly: wire.membershipRevision), rev > 0
                else { throw ClientProjectionError.invalidMessagePayload }
                roomID = try RoomID(wireBytes: wire.roomID)
                membershipRevision = rev
                isTransfer = false; isDissolved = false
                affectedUser = nil; actionRaw = nil
                snapshotViewer = wire.hasSnapshotViewer ? wire.snapshotViewer : nil
            case .membershipChanged(let wire):
                guard record.projectionKind == "membership",
                      let rev = Int64(exactly: wire.membershipRevision), rev > 0,
                      let decodedAction = RealtimeWirePrimitivesCodec.decode(membershipAction: wire.action)
                else { throw ClientProjectionError.invalidMessagePayload }
                roomID = try RoomID(wireBytes: wire.roomID)
                membershipRevision = rev
                isTransfer = false; isDissolved = false
                affectedUser = try UserID(wireBytes: wire.targetUserID)
                actionRaw = decodedAction.rawValue
                snapshotViewer = wire.hasSnapshotViewer ? wire.snapshotViewer : nil
            case .ownershipTransferred(let wire):
                guard record.projectionKind == "membership",
                      let rev = Int64(exactly: wire.membershipRevision), rev > 0
                else { throw ClientProjectionError.invalidMessagePayload }
                roomID = try RoomID(wireBytes: wire.roomID)
                membershipRevision = rev
                isTransfer = true; isDissolved = false
                affectedUser = nil; actionRaw = "transfer"
                snapshotViewer = wire.hasSnapshotViewer ? wire.snapshotViewer : nil
            case .groupDissolved(let wire):
                guard record.projectionKind == "membership",
                      let rev = Int64(exactly: wire.membershipRevision), rev > 0
                else { throw ClientProjectionError.invalidMessagePayload }
                if wire.hasActorUserID { _ = try UserID(wireBytes: wire.actorUserID) }
                if wire.hasPreviousOwnerUserID { _ = try UserID(wireBytes: wire.previousOwnerUserID) }
                if wire.hasRoomSequence {
                    guard wire.roomSequence > 0, wire.roomSequence <= UInt64(Int64.max) else {
                        throw ClientProjectionError.invalidMessagePayload
                    }
                    if let expectedRoomSequence, wire.roomSequence != expectedRoomSequence {
                        throw ClientProjectionError.invalidMessagePayload
                    }
                }
                if wire.hasServerCreatedAtMs, wire.serverCreatedAtMs < 0 {
                    throw ClientProjectionError.invalidMessagePayload
                }
                roomID = try RoomID(wireBytes: wire.roomID)
                membershipRevision = rev
                isTransfer = false; isDissolved = true
                affectedUser = nil; actionRaw = "dissolve"
                snapshotViewer = wire.hasSnapshotViewer ? wire.snapshotViewer : nil
            }
        } catch {
            throw ClientProjectionError.invalidMessagePayload
        }
        guard expectedRoomID == nil || expectedRoomID == roomID else { throw ClientProjectionError.invalidMessagePayload }
        let isLifecycle = isTransfer || isDissolved
        let memberEffect = record.projectionKind == "membership" && !isLifecycle
            ? try LocalMemberEffect(record: record, expectedRoomID: expectedRoomID, expectedRoomSequence: expectedRoomSequence, isRoomEvent: isRoomEvent) : nil
        let currentUserID: String? = try Row.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton = 1")?["user_id"]
        let table = target.table("room_membership_states")
        let prior = try Row.fetchOne(db, sql: "SELECT membership_revision, source_event_id, is_member FROM \(table) WHERE room_id = ?", arguments: [roomID.rawValue])
        let priorRevision = try prior.map { try effectInteger($0, "membership_revision") } ?? 0
        let priorIsMember: Bool = prior?["is_member"] ?? true
        // Transfer changes roles, not the viewer's membership grant.
        let isOwnEvent = record.projectionKind == "room" || isDissolved || affectedUser?.rawValue == currentUserID
        var ownRevision = isOwnEvent ? membershipRevision : nil
        var ownSource = record.sourceEventID.rawValue
        var isMember = !isDissolved && (actionRaw != "remove" || !isOwnEvent)
        // Only snapshot state has an authoritative viewer revision carried across unrelated member changes.
        if case .snapshotShadow = target, let viewer = snapshotViewer {
            guard let revSigned = Int64(exactly: viewer.viewerMembershipRevision), revSigned > 0,
                  let source = try? EventID(wireBytes: viewer.viewerMembershipSourceEventID) else {
                throw ClientProjectionError.invalidMessagePayload
            }
            ownRevision = revSigned; ownSource = source.rawValue; isMember = viewer.viewerIsMember
        }
        if let revision = ownRevision {
            if revision < priorRevision { return }
            if revision == priorRevision {
                guard (prior?["source_event_id"] as String?) == ownSource, priorIsMember == isMember else {
                    throw ClientProjectionError.invalidMessagePayload
                }
                // Replaying a grant must not recreate a room removed by an authoritative snapshot.
                if case .live = target, try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM room_profile_projections WHERE room_id = ?)", arguments: [roomID.rawValue]) != true { return }
            } else {
                try db.execute(sql: "INSERT INTO \(table) (room_id, membership_revision, source_event_id, is_member) VALUES (?, ?, ?, ?) ON CONFLICT(room_id) DO UPDATE SET membership_revision = excluded.membership_revision, source_event_id = excluded.source_event_id, is_member = excluded.is_member", arguments: [roomID.rawValue, revision, ownSource, isMember])
            }
            if !isMember {
                try purgeRoomProjection(roomID: roomID.rawValue, target: target, db: db)
                return
            }
        } else {
            if !priorIsMember { return }
        }
        if let memberEffect { try applyMemberEffect(memberEffect, target: target, db: db) }
        if isTransfer {
            for member in [LocalMemberEffect.OwnershipMember.previousOwner, .newOwner] {
                try applyMemberEffect(LocalMemberEffect(record: record, ownershipMember: member,
                    expectedRoomID: expectedRoomID, expectedRoomSequence: expectedRoomSequence, isRoomEvent: isRoomEvent), target: target, db: db)
            }
        }
        if ownRevision == nil {
            if let profile = try Row.fetchOne(db, sql: "SELECT membership_revision FROM \(target.table("room_profile_projections")) WHERE room_id = ?", arguments: [roomID.rawValue]),
               try effectInteger(profile, "membership_revision") > membershipRevision { return }
        }
        try persist(ClientRoomProfileProjection(record: record, isRoomEvent: isRoomEvent), target: target, db: db)
        if case .live = target, let revision = ownRevision, revision > priorRevision, isMember {
            try enqueueGrantedRoomRecovery(roomID: roomID, db: db)
        }
    }

    static func purgeRoomProjection(roomID: String, target: ProjectionTableTarget = .live, db: Database) throws {
        if case .live = target {
            // Remove authorization-dependent recovery before deleting display
            // projections. State deletion also invalidates cached summaries;
            // removing work last prevents invalidation from resurrecting it.
            try db.execute(sql: "DELETE FROM room_sync_states WHERE room_id = ?", arguments: [roomID])
            try db.execute(sql: "DELETE FROM room_latest_visible WHERE room_id = ?", arguments: [roomID])
            try db.execute(sql: "DELETE FROM room_recovery_work WHERE room_id = ?", arguments: [roomID])
            try db.execute(sql: "DELETE FROM room_event_tail_cursors WHERE room_id = ?", arguments: [roomID])
            try db.execute(sql: "DELETE FROM room_event_gaps WHERE room_id = ?", arguments: [roomID])
            let messageIDs = try String.fetchAll(db, sql: "SELECT message_id FROM message_projections WHERE room_id = ?", arguments: [roomID])
            for messageID in messageIDs { try enqueueMessageSearchDeletionJob(messageID: messageID, db: db) }
        }
        for table in [
            "message_effects", "message_tombstones", "message_projections",
            "moderation_projections", "room_control_projections", "room_profile_projections", "account_room_heads",
            "conversation_states", "timeline_activity_projections",
            "group_pinned_messages", "pin_effects", "group_announcements", "announcement_effects", "group_avatar_invalidations", "group_avatar_effects", "group_nickname_invalidations", "group_nickname_effects", "group_role_policies", "role_policy_effects", "group_role_policy_baselines", "role_policy_recovery_requests",
            "group_member_roles", "member_effects", "group_permission_revisions", "group_events",
            "group_event_cursors", "conversation_summaries", "conversation_list_entries",
        ] {
            if case .snapshotShadow = target, !snapshotOrdinaryBankTables.contains(table) { continue }
            try db.execute(sql: "DELETE FROM \(target.table(table)) WHERE room_id = ?", arguments: [roomID])
        }
    }

    private static func pinShouldReplace(
        _ current: Row, source: String, sequence: Int64, digest: Data,
        isPinned: Bool, updatedAt: Double
    ) throws -> Bool {
        let oldSource: String? = current["source_event_id"]
        let oldSequence = try effectInteger(current, "room_sequence")
        guard oldSource != nil, (current["canonical_digest"] as Data?) != nil else { throw ClientProjectionError.invalidMessagePayload }
        if source == oldSource {
            guard (current["canonical_digest"] as Data?) == digest,
                  (current["is_pinned"] as Bool) == isPinned,
                  (current["updated_at"] as Double) == updatedAt,
                  sequence == oldSequence
            else { throw ClientProjectionError.invalidMessagePayload }
            return false
        }
        guard oldSequence != sequence else { throw ClientProjectionError.invalidMessagePayload }
        return sequence > oldSequence
    }

    private static func applyPinnedMessage(
        _ effect: LocalPinnedMessageEffect,
        target: ProjectionTableTarget = .live,
        db: Database
    ) throws {
        let receipts = target.table("pin_effects")
        let pins = target.table("group_pinned_messages")
        let sequence = effect.roomSequence
        let receipt = try Row.fetchOne(db, sql: "SELECT * FROM \(receipts) WHERE source_event_id = ? AND room_id = ?", arguments: [effect.sourceEventID.rawValue, effect.roomID.rawValue])
        if let receipt {
            let oldSequence = try effectInteger(receipt, "room_sequence")
            guard (receipt["message_id"] as String) == effect.messageID.rawValue,
                  (receipt["canonical_digest"] as Data) == effect.digest,
                  oldSequence == sequence
            else { throw ClientProjectionError.invalidMessagePayload }
        } else {
            try db.execute(sql: "INSERT INTO \(receipts) (source_event_id, room_id, message_id, room_sequence, canonical_digest) VALUES (?, ?, ?, ?, ?)", arguments: [effect.sourceEventID.rawValue, effect.roomID.rawValue, effect.messageID.rawValue, sequence, effect.digest])
        }
        let updatedAt = Double(effect.updatedAtMilliseconds) / 1_000
        if let current = try Row.fetchOne(db, sql: "SELECT * FROM \(pins) WHERE room_id = ? AND message_id = ?", arguments: [effect.roomID.rawValue, effect.messageID.rawValue]) {
            guard try pinShouldReplace(current, source: effect.sourceEventID.rawValue,
                sequence: sequence, digest: effect.digest, isPinned: effect.isPinned,
                updatedAt: updatedAt)
            else { return }
        }
        try db.execute(sql: """
            INSERT INTO \(pins) (room_id, message_id, is_pinned, room_sequence, updated_at, source_event_id, canonical_digest)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(room_id, message_id) DO UPDATE SET is_pinned = excluded.is_pinned,
                room_sequence = excluded.room_sequence, updated_at = excluded.updated_at,
                source_event_id = excluded.source_event_id, canonical_digest = excluded.canonical_digest
            """, arguments: [effect.roomID.rawValue, effect.messageID.rawValue, effect.isPinned, sequence, updatedAt, effect.sourceEventID.rawValue, effect.digest])
    }

    static func preservePinnedMessagesInSnapshot(db: Database) throws {
        let pins = snapshotShadowTable(for: "group_pinned_messages")
        let rooms = snapshotShadowTable(for: "room_profile_projections")
        let receipts = snapshotShadowTable(for: "pin_effects")
        // Check candidate receipts before SQL ordering can exclude a corrupt value.
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM (
                    SELECT room_sequence FROM \(pins)
                    UNION ALL SELECT room_sequence FROM \(receipts)
                    UNION ALL
                    SELECT live.room_sequence FROM pin_effects AS live
                    WHERE EXISTS (SELECT 1 FROM \(rooms) AS room
                        WHERE room.room_id = live.room_id AND room.is_group_event_authorized = 1)
                       OR EXISTS (SELECT 1 FROM \(pins) AS state
                        WHERE state.room_id = live.room_id AND state.message_id = live.message_id)
                       OR EXISTS (SELECT 1 FROM \(receipts) AS incoming
                        WHERE incoming.source_event_id = live.source_event_id AND incoming.room_id = live.room_id)
                ) WHERE typeof(room_sequence) <> 'integer' OR room_sequence <= 0
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        let rows = try Row.fetchCursor(db, sql: """
            SELECT live.* FROM group_pinned_messages AS live
            JOIN \(rooms) AS room ON room.room_id = live.room_id
            WHERE room.is_group_event_authorized = 1
            """)
        while let live = try rows.next() {
            let room: String = live["room_id"], message: String = live["message_id"]
            let sequence = try effectInteger(live, "room_sequence")
            guard let source = live["source_event_id"] as String?, let digest = live["canonical_digest"] as Data?
            else { throw ClientProjectionError.invalidMessagePayload }
            if let current = try Row.fetchOne(db, sql: "SELECT * FROM \(pins) WHERE room_id = ? AND message_id = ?", arguments: [room, message]) {
                guard try pinShouldReplace(current, source: source, sequence: sequence, digest: digest, isPinned: live["is_pinned"], updatedAt: live["updated_at"]) else { continue }
            }
            try db.execute(sql: """
                INSERT INTO \(pins) (room_id, message_id, is_pinned, room_sequence, updated_at, source_event_id, canonical_digest)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(room_id, message_id) DO UPDATE SET is_pinned = excluded.is_pinned,
                    room_sequence = excluded.room_sequence, updated_at = excluded.updated_at,
                    source_event_id = excluded.source_event_id, canonical_digest = excluded.canonical_digest
                """, arguments: [room, message, live["is_pinned"] as Bool, sequence, live["updated_at"] as Double, source, digest])
        }
        // Only keep receipts covered by retained state. Removed rooms/items do
        // not carry independent historical proof into a new snapshot bank.
        let covered = "live.room_sequence <= state.room_sequence"
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM pin_effects AS live
                JOIN \(receipts) AS incoming ON incoming.source_event_id = live.source_event_id AND incoming.room_id = live.room_id
                WHERE (live.message_id <> incoming.message_id OR live.canonical_digest <> incoming.canonical_digest
                    OR live.room_sequence <> incoming.room_sequence)
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        try db.execute(sql: """
            INSERT INTO \(receipts)
            SELECT live.* FROM pin_effects AS live
            JOIN \(pins) AS state ON state.room_id = live.room_id AND state.message_id = live.message_id
            WHERE \(covered)
            ON CONFLICT(source_event_id, room_id) DO NOTHING
            """)
    }

    private static func applyAnnouncement(
        _ effect: LocalAnnouncementEffect,
        target: ProjectionTableTarget = .live,
        db: Database
    ) throws {
        let receipts = target.table("announcement_effects")
        let announcements = target.table("group_announcements")
        if let receipt = try Row.fetchOne(db, sql: "SELECT * FROM \(receipts) WHERE source_event_id = ? AND room_id = ?", arguments: [effect.sourceEventID.rawValue, effect.roomID.rawValue]) {
            let sequence = try effectInteger(receipt, "room_sequence")
            guard (try effectInteger(receipt, "revision")) == effect.revision,
                  (receipt["canonical_digest"] as Data) == effect.digest,
                  sequence == effect.roomSequence
            else { throw ClientProjectionError.invalidMessagePayload }
            return
        }
        try db.execute(sql: "INSERT INTO \(receipts) (source_event_id, room_id, revision, room_sequence, canonical_digest) VALUES (?, ?, ?, ?, ?)", arguments: [effect.sourceEventID.rawValue, effect.roomID.rawValue, effect.revision, effect.roomSequence, effect.digest])
        let sequence = effect.roomSequence
        if let current = try Row.fetchOne(db, sql: "SELECT * FROM \(announcements) WHERE room_id = ?", arguments: [effect.roomID.rawValue]) {
            let revision = try effectInteger(current, "revision")
            let currentSequence = try effectInteger(current, "room_sequence")
            if revision > effect.revision { return }
            if revision == effect.revision {
                let source: String? = current["source_event_id"]
                guard (current["body"] as String) == effect.body,
                      (current["updated_at"] as Double) == Double(effect.updatedAtMilliseconds) / 1_000,
                      source == effect.sourceEventID.rawValue && (current["canonical_digest"] as Data?) == effect.digest,
                      currentSequence == sequence
                else { throw ClientProjectionError.invalidMessagePayload }
            }
        }
        try db.execute(sql: """
            INSERT INTO \(announcements) (room_id, body, revision, room_sequence, updated_at, source_event_id, canonical_digest)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(room_id) DO UPDATE SET body = excluded.body, revision = excluded.revision,
                room_sequence = excluded.room_sequence, updated_at = excluded.updated_at,
                source_event_id = excluded.source_event_id, canonical_digest = excluded.canonical_digest
            """, arguments: [effect.roomID.rawValue, effect.body, effect.revision, sequence, Double(effect.updatedAtMilliseconds) / 1_000, effect.sourceEventID.rawValue, effect.digest])
    }

    static func preserveRolePoliciesInSnapshot(db: Database) throws {
        let policies = snapshotShadowTable(for: "group_role_policies")
        let rooms = snapshotShadowTable(for: "room_profile_projections")
        let revisions = snapshotShadowTable(for: "group_permission_revisions")
        // Validate both banks before ordering or MAX can hide an invalid value.
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM (
                    SELECT revision, room_sequence FROM \(policies)
                    UNION ALL
                    SELECT live.revision, live.room_sequence FROM group_role_policies AS live
                    JOIN \(rooms) AS room ON room.room_id = live.room_id
                    WHERE room.is_group_event_authorized = 1
                    UNION ALL SELECT revision, NULL FROM \(revisions)
                    UNION ALL
                    SELECT live.revision, NULL FROM group_permission_revisions AS live
                    JOIN \(rooms) AS room ON room.room_id = live.room_id
                    WHERE room.is_group_event_authorized = 1
                ) WHERE typeof(revision) <> 'integer' OR revision <= 0
                   OR (room_sequence IS NOT NULL AND (typeof(room_sequence) <> 'integer' OR room_sequence <= 0))
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        let rows = try Row.fetchAll(db, sql: """
            SELECT live.* FROM group_role_policies AS live JOIN \(rooms) AS room ON room.room_id = live.room_id
            WHERE room.is_group_event_authorized = 1
            """)
        for live in rows {
            let room: String = live["room_id"]
            let role: String = live["role"]
            let revision = try effectInteger(live, "revision")
            var sequence = try optionalEffectInteger(live, "room_sequence")
            var source: String? = live["source_event_id"]
            var digest: Data? = live["canonical_digest"]
            if let current = try Row.fetchOne(db, sql: "SELECT * FROM \(policies) WHERE room_id = ? AND role = ?", arguments: [room, role]) {
                let currentRevision = try effectInteger(current, "revision")
                let currentSequence = try optionalEffectInteger(current, "room_sequence")
                if currentRevision > revision { continue }
                if currentRevision == revision {
                    let currentSource: String? = current["source_event_id"]
                    guard (current["permissions"] as Data) == (live["permissions"] as Data),
                          currentSource == nil || source == nil || (currentSource == source && (current["canonical_digest"] as Data?) == digest),
                          sequence == nil || currentSequence == nil || sequence == currentSequence
                    else { throw ClientProjectionError.invalidMessagePayload }
                    source = source ?? currentSource
                    digest = digest ?? current["canonical_digest"]
                    sequence = sequence ?? currentSequence
                }
            }
            try db.execute(sql: """
                INSERT INTO \(policies) (room_id, role, permissions, revision, room_sequence, source_event_id, canonical_digest)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(room_id, role) DO UPDATE SET permissions = excluded.permissions, revision = excluded.revision,
                    room_sequence = excluded.room_sequence, source_event_id = excluded.source_event_id, canonical_digest = excluded.canonical_digest
                """, arguments: [room, role, live["permissions"] as Data, revision, sequence, source, digest])
        }
        // A role's independent ordering never lowers the global revision used
        // by commands, including when the other role is not locally known.
        try db.execute(sql: """
            INSERT INTO \(revisions) (room_id, revision)
            SELECT live.room_id, live.revision FROM group_permission_revisions AS live
            JOIN \(rooms) AS room ON room.room_id = live.room_id
            WHERE room.is_group_event_authorized = 1
            ON CONFLICT(room_id) DO UPDATE SET revision = MAX(\(revisions).revision, excluded.revision)
            """)
    }

    private static func applyRolePolicy(
        _ effect: LocalRolePolicyEffect,
        target: ProjectionTableTarget = .live,
        db: Database
    ) throws {
        let receipts = target.table("role_policy_effects")
        let policies = target.table("group_role_policies")
        let revisions = target.table("group_permission_revisions")
        if let current = try Row.fetchOne(db, sql: "SELECT revision FROM \(revisions) WHERE room_id = ?", arguments: [effect.roomID.rawValue]) {
            _ = try effectInteger(current, "revision")
        }
        if let receipt = try Row.fetchOne(db, sql: "SELECT * FROM \(receipts) WHERE source_event_id = ? AND room_id = ?", arguments: [effect.sourceEventID.rawValue, effect.roomID.rawValue]) {
            let sequence = try effectInteger(receipt, "room_sequence")
            guard (receipt["role"] as String) == effect.role.rawValue,
                  (try effectInteger(receipt, "revision")) == effect.revision,
                  (receipt["canonical_digest"] as Data) == effect.digest,
                  sequence == effect.roomSequence
            else { throw ClientProjectionError.invalidMessagePayload }
            return
        }
        try db.execute(sql: "INSERT INTO \(receipts) (source_event_id, room_id, role, revision, room_sequence, canonical_digest) VALUES (?, ?, ?, ?, ?, ?)", arguments: [effect.sourceEventID.rawValue, effect.roomID.rawValue, effect.role.rawValue, effect.revision, effect.roomSequence, effect.digest])
        if let baseline = try Row.fetchOne(db, sql: "SELECT * FROM \(target.table("group_role_policy_baselines")) WHERE room_id = ?", arguments: [effect.roomID.rawValue]), (try effectInteger(baseline, "permission_revision")) >= effect.revision {
            if (try effectInteger(baseline, "permission_revision")) == effect.revision {
                let column = effect.role == .admin ? "admin_permissions" : "member_permissions"
                guard (baseline[column] as Data) == effect.encodedPermissions else { throw ClientProjectionError.invalidMessagePayload }
            }
            return
        }
        let sequence = effect.roomSequence
        if let current = try Row.fetchOne(db, sql: "SELECT * FROM \(policies) WHERE room_id = ? AND role = ?", arguments: [effect.roomID.rawValue, effect.role.rawValue]) {
            let revision = try effectInteger(current, "revision")
            let currentSequence = try effectInteger(current, "room_sequence")
            if revision > effect.revision { return }
            if revision == effect.revision {
                let source: String? = current["source_event_id"]
                guard (current["permissions"] as Data) == effect.encodedPermissions,
                      source == effect.sourceEventID.rawValue && (current["canonical_digest"] as Data?) == effect.digest,
                      currentSequence == sequence
                else { throw ClientProjectionError.invalidMessagePayload }
            }
        }
        try db.execute(sql: """
            INSERT INTO \(policies) (room_id, role, permissions, revision, room_sequence, source_event_id, canonical_digest)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(room_id, role) DO UPDATE SET permissions = excluded.permissions, revision = excluded.revision,
                room_sequence = excluded.room_sequence, source_event_id = excluded.source_event_id, canonical_digest = excluded.canonical_digest
            """, arguments: [effect.roomID.rawValue, effect.role.rawValue, effect.encodedPermissions, effect.revision, sequence, effect.sourceEventID.rawValue, effect.digest])
        try db.execute(sql: "INSERT INTO \(revisions) (room_id, revision) VALUES (?, ?) ON CONFLICT(room_id) DO UPDATE SET revision = MAX(\(revisions).revision, excluded.revision)", arguments: [effect.roomID.rawValue, effect.revision])
    }

    private static func applyMemberEffect(_ effect: LocalMemberEffect, target: ProjectionTableTarget, db: Database) throws {
        let effects = target.table("member_effects")
        let roles = target.table("group_member_roles")
        if let prior = try Row.fetchOne(db, sql: "SELECT * FROM \(effects) WHERE (source_event_id = ? AND user_id = ?) OR (room_id = ? AND user_id = ? AND membership_revision = ?)",
            arguments: [effect.source, effect.user, effect.room, effect.user, effect.revision]) {
            let priorSequence = try optionalEffectInteger(prior, "room_sequence")
            _ = try effectInteger(prior, "projection_sequence")
            guard try effectInteger(prior, "membership_revision") == effect.revision,
                  (prior["source_event_id"] as String) == effect.source,
                  (prior["canonical_digest"] as Data) == effect.digest,
                  priorSequence == nil || effect.roomSequence == nil || priorSequence == effect.roomSequence
            else { throw ClientProjectionError.invalidMessagePayload }
            try db.execute(sql: "UPDATE \(effects) SET room_sequence = COALESCE(room_sequence, ?) WHERE source_event_id = ? AND user_id = ?", arguments: [effect.roomSequence, effect.source, effect.user])
        } else {
            try db.execute(sql: "INSERT INTO \(effects) (source_event_id, room_id, user_id, membership_revision, action, role, room_sequence, projection_sequence, canonical_digest) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                arguments: [effect.source, effect.room, effect.user, effect.revision, effect.action, effect.role, effect.roomSequence, effect.projectionSequence, effect.digest])
        }
        // Keep old source identities for conflict detection, but only the newest
        // member revision can change the visible role (including its absence).
        // Validate every revision before reducing: MAX alone can hide a smaller REAL.
        guard let history = try Row.fetchOne(db, sql: """
            SELECT CASE WHEN MIN(CASE WHEN typeof(membership_revision) = 'integer'
                AND membership_revision > 0 THEN 1 ELSE 0 END) = 1
                THEN MAX(membership_revision) ELSE NULL END AS latest
            FROM \(effects) WHERE room_id = ? AND user_id = ?
            """, arguments: [effect.room, effect.user]) else {
            throw ClientProjectionError.invalidMessagePayload
        }
        guard try effectInteger(history, "latest") == effect.revision else { return }
        if let role = effect.role {
            guard let stored = try Row.fetchOne(db, sql: "SELECT room_sequence, projection_sequence FROM \(effects) WHERE source_event_id = ? AND user_id = ?", arguments: [effect.source, effect.user]) else {
                throw ClientProjectionError.invalidMessagePayload
            }
            let projectionSequence = try effectInteger(stored, "projection_sequence")
            let storedSequence = try optionalEffectInteger(stored, "room_sequence") ?? projectionSequence
            try db.execute(sql: "INSERT INTO \(roles) (room_id, user_id, role, membership_revision, room_sequence) VALUES (?, ?, ?, ?, ?) ON CONFLICT(room_id, user_id) DO UPDATE SET role = excluded.role, membership_revision = excluded.membership_revision, room_sequence = excluded.room_sequence",
                arguments: [effect.room, effect.user, role, effect.revision, storedSequence])
        } else {
            try db.execute(sql: "DELETE FROM \(roles) WHERE room_id = ? AND user_id = ?", arguments: [effect.room, effect.user])
        }
    }

    static func applyGroupCapability(
        _ record: ClientSyncRecord,
        target: ProjectionTableTarget = .live,
        expectedRoomSequence: UInt64? = nil,
        expectedRoomID: RoomID? = nil,
        db: Database
    ) throws {
        let envelope = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
        switch envelope.kind {
        case .pinnedMessageChanged?:
            try applyPinnedMessage(LocalPinnedMessageEffect(record: record, expectedRoomSequence: expectedRoomSequence, expectedRoomID: expectedRoomID), target: target, db: db)
        case .announcementChanged?:
            try applyAnnouncement(LocalAnnouncementEffect(record: record, expectedRoomSequence: expectedRoomSequence, expectedRoomID: expectedRoomID), target: target, db: db)
        case .groupAvatarChanged?:
            try applyGroupAvatarInvalidation(LocalGroupAvatarEffect(record: record, expectedRoomSequence: expectedRoomSequence, expectedRoomID: expectedRoomID), target: target, db: db)
        case .groupNicknameChanged?:
            try applyGroupNicknameInvalidation(LocalGroupNicknameEffect(record: record, expectedRoomSequence: expectedRoomSequence, expectedRoomID: expectedRoomID), target: target, db: db)
        case .rolePermissionsChanged?:
            try applyRolePolicy(LocalRolePolicyEffect(record: record, expectedRoomSequence: expectedRoomSequence, expectedRoomID: expectedRoomID), target: target, db: db)
        case .memberRoleChanged?:
            try applyMemberEffect(LocalMemberEffect(record: record, expectedRoomID: expectedRoomID,
                expectedRoomSequence: expectedRoomSequence, isRoomEvent: true), target: target, db: db)
        default: throw ClientProjectionError.invalidMessagePayload
        }
    }

    static func applyModeration(_ record: ClientSyncRecord, expectedRoomID: RoomID, db: Database) throws {
        let envelope = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
        switch envelope.kind {
        case .memberMuted?:
            let projection = try ClientModerationProjection(record: record)
            guard projection.roomID == expectedRoomID, projection.roomSequence == record.sequence else {
                throw ClientProjectionError.invalidMessagePayload
            }
            try persist(projection, db: db)
        case .roomFreezeChanged?:
            let projection = try ClientRoomControlProjection(record: record)
            guard projection.roomID == expectedRoomID, projection.roomSequence == record.sequence else {
                throw ClientProjectionError.invalidMessagePayload
            }
            try persist(projection, db: db)
        default: throw ClientProjectionError.invalidMessagePayload
        }
    }

    private static func persist(_ projection: ClientModerationProjection, target: ProjectionTableTarget = .live, db: Database) throws {
        let table = target.table("moderation_projections")
        if let existing = try Row.fetchOne(db, sql: "SELECT room_id, room_sequence, actor_user_id, target_user_id, mute_until, server_created_at FROM \(table) WHERE source_event_id = ?", arguments: [projection.sourceEventID.rawValue]) {
            let roomID: String = existing["room_id"]
            let sequence = try storageInteger(existing, column: "room_sequence")
            let actorUserID: String = existing["actor_user_id"]
            let targetUserID: String = existing["target_user_id"]
            let muteUntil: Double = existing["mute_until"]
            let createdAt: Double = existing["server_created_at"]
            guard roomID == projection.roomID.rawValue, sequence == (try storageInteger(projection.roomSequence)),
                  actorUserID == projection.actorUserID.rawValue, targetUserID == projection.targetUserID.rawValue,
                  muteUntil == projection.muteUntil.timeIntervalSince1970, createdAt == projection.createdAt.timeIntervalSince1970
            else { throw ClientProjectionError.invalidMessagePayload }
            return
        }
        try db.execute(sql: "INSERT INTO \(table) (source_event_id, room_id, room_sequence, actor_user_id, target_user_id, mute_until, server_created_at) VALUES (?, ?, ?, ?, ?, ?, ?)", arguments: [projection.sourceEventID.rawValue, projection.roomID.rawValue, try storageInteger(projection.roomSequence), projection.actorUserID.rawValue, projection.targetUserID.rawValue, projection.muteUntil.timeIntervalSince1970, projection.createdAt.timeIntervalSince1970])
    }

    private static func persist(_ projection: ClientRoomControlProjection, target: ProjectionTableTarget = .live, db: Database) throws {
        let table = target.table("room_control_projections")
        if let existing = try Row.fetchOne(db, sql: "SELECT room_sequence FROM \(table) WHERE room_id = ?", arguments: [projection.roomID.rawValue]) {
            let sequence = try storageInteger(existing, column: "room_sequence")
            let projectionSequence = try storageInteger(projection.roomSequence)
            guard sequence < projectionSequence else {
                if sequence == projectionSequence { return }
                throw ClientProjectionError.invalidMessagePayload
            }
        }
        try db.execute(sql: "INSERT INTO \(table) (room_id, source_event_id, room_sequence, actor_user_id, is_frozen, server_created_at) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(room_id) DO UPDATE SET source_event_id = excluded.source_event_id, room_sequence = excluded.room_sequence, actor_user_id = excluded.actor_user_id, is_frozen = excluded.is_frozen, server_created_at = excluded.server_created_at", arguments: [projection.roomID.rawValue, projection.sourceEventID.rawValue, try storageInteger(projection.roomSequence), projection.actorUserID.rawValue, projection.isFrozen, projection.createdAt.timeIntervalSince1970])
    }

    private static func persist(_ projection: ClientRoomProfileProjection, target: ProjectionTableTarget = .live, db: Database) throws {
        let table = target.table("room_profile_projections")
        if let existing = try Row.fetchOne(db, sql: "SELECT source_event_id, title, owner_user_id, capacity_class, membership_revision, created_at FROM \(table) WHERE room_id = ?", arguments: [projection.roomID.rawValue]) {
            let sourceEventID: String = existing["source_event_id"]; let title: String = existing["title"]
            let ownerUserID: String = existing["owner_user_id"]; let rawCapacityClass: String = existing["capacity_class"]
            let membershipRevision = try storageInteger(existing, column: "membership_revision"); let createdAt: Double = existing["created_at"]
            let incomingRevision = try storageInteger(projection.membershipRevision)
            guard let existingCapacity = GroupCapacityClass(rawValue: rawCapacityClass),
                  title == projection.title,
                  createdAt == projection.createdAt.timeIntervalSince1970
            else { throw ClientProjectionError.invalidMessagePayload }
            if membershipRevision > incomingRevision {
                guard !(existingCapacity == .standard && projection.capacityClass == .large) else {
                    throw ClientProjectionError.invalidMessagePayload
                }
                return
            }
            if membershipRevision == incomingRevision {
                guard sourceEventID == projection.sourceEventID.rawValue,
                      ownerUserID == projection.ownerUserID.rawValue,
                      existingCapacity == projection.capacityClass
                else { throw ClientProjectionError.invalidMessagePayload }
            } else {
                // Allow monotonic one-way promotion (.standard -> .large), reject downgrade (.large -> .standard).
                guard !(existingCapacity == .large && projection.capacityClass == .standard) else {
                    throw ClientProjectionError.invalidMessagePayload
                }
            }
            try db.execute(
                sql: """
                    UPDATE \(table)
                    SET source_event_id = ?,
                        owner_user_id = ?,
                        capacity_class = ?,
                        membership_revision = ?,
                        is_group_event_authorized = 1
                    WHERE room_id = ?
                    """,
                arguments: [projection.sourceEventID.rawValue, projection.ownerUserID.rawValue, projection.capacityClass.rawValue, incomingRevision, projection.roomID.rawValue]
            )
            return
        }
        try db.execute(sql: "INSERT INTO \(table) (room_id, source_event_id, title, owner_user_id, capacity_class, membership_revision, is_group_event_authorized, created_at) VALUES (?, ?, ?, ?, ?, ?, 1, ?)", arguments: [projection.roomID.rawValue, projection.sourceEventID.rawValue, projection.title, projection.ownerUserID.rawValue, projection.capacityClass.rawValue, try storageInteger(projection.membershipRevision), projection.createdAt.timeIntervalSince1970])
    }

    private static func decodeModerationProjection(_ row: Row) throws -> ClientModerationProjection {
        let sequence = UInt64(try effectInteger(row, "room_sequence"))
        return try .init(
            sourceEventID: .init(row["source_event_id"] as String),
            roomID: .init(row["room_id"] as String), roomSequence: sequence,
            actorUserID: .init(row["actor_user_id"] as String),
            targetUserID: .init(row["target_user_id"] as String),
            muteUntil: Date(timeIntervalSince1970: row["mute_until"] as Double),
            createdAt: Date(timeIntervalSince1970: row["server_created_at"] as Double)
        )
    }

    static func decodeRoomControlProjection(_ row: Row) throws -> ClientRoomControlProjection {
        let sourceEventID: EventID = try .init(row["source_event_id"] as String)
        let roomID: RoomID = try .init(row["room_id"] as String)
        let actorUserID: UserID = try .init(row["actor_user_id"] as String)
        let sequence = try projectionStorageUnsigned(row, column: "room_sequence")
        guard sequence > 0 else { throw ClientProjectionError.invalidMessagePayload }
        return try .init(sourceEventID: sourceEventID, roomID: roomID, roomSequence: sequence, actorUserID: actorUserID, isFrozen: row["is_frozen"], createdAt: Date(timeIntervalSince1970: row["server_created_at"] as Double))
    }

    static func decodeRoomProfileProjection(_ row: Row) throws -> ClientRoomProfileProjection {
        guard let capacityClass = GroupCapacityClass(rawValue: row["capacity_class"] as String) else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return try .init(
            sourceEventID: .init(row["source_event_id"] as String),
            roomID: .init(row["room_id"] as String),
            title: row["title"],
            ownerUserID: .init(row["owner_user_id"] as String),
            capacityClass: capacityClass,
            membershipRevision: storageUnsigned(row, column: "membership_revision"),
            createdAt: Date(timeIntervalSince1970: row["created_at"] as Double)
        )
    }
}
