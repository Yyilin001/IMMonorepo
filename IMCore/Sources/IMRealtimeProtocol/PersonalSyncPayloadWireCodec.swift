import Foundation
import IMCore

public extension IMPersonalSyncPayload {
    /// True only for server-internal Stage 1 outbox candidates that must never cross external wire boundaries.
    var isOutboxOnlyCandidate: Bool {
        if case .directReadReceiptCandidate? = kind { return true }
        return false
    }

    /// Canonical personal-stream `projection_kind` string (18 incremental kinds).
    var projectionKind: String? {
        switch kind {
        case .groupCreated?:
            return "room"
        case .membershipChanged?, .ownershipTransferred?, .groupDissolved?:
            return "membership"
        case .roomHead?:
            return "room_head"
        case .relationship?:
            return "relationship"
        case .userBlock?:
            return "user_block"
        case .strangerMessagePermission?:
            return "stranger_message_permission"
        case .userAddPermission?:
            return "user_add_permission"
        case .liveActivityPreferences?:
            return "live_activity_preferences"
        case .readReceiptPreferences?:
            return "read_receipt_preferences"
        case .directReadReceipt?, .directReadReceiptCandidate?:
            return "direct_read_receipt"
        case .ownReadWatermark?:
            return "own_read_watermark"
        case .conversationState?:
            return "conversation_state"
        case .favoriteSnapshot?:
            return "favorite_snapshot"
        case .contactAlias?:
            return "contact_alias"
        case .directRoomProfile?:
            return "direct_room_profile"
        case .timelineActivity?:
            return "timeline_activity"
        case .directSendingCapability?:
            return "direct_sending_capability"
        case .profileInvalidation?:
            return "profile_invalidation"
        case nil:
            return nil
        }
    }

    /// Room scope UUID for room-scoped personal projections (used for `scope_room_id` and room-revocation gates).
    func scopeRoomUUID() throws -> UUID? {
        switch kind {
        case .groupCreated(let v)?: return try UUID(wireBytes: v.roomID)
        case .membershipChanged(let v)?: return try UUID(wireBytes: v.roomID)
        case .ownershipTransferred(let v)?: return try UUID(wireBytes: v.roomID)
        case .groupDissolved(let v)?: return try UUID(wireBytes: v.roomID)
        case .roomHead(let v)?: return try UUID(wireBytes: v.roomID)
        case .directReadReceipt(let v)?: return try UUID(wireBytes: v.roomID)
        case .directReadReceiptCandidate(let v)?: return try UUID(wireBytes: v.roomID)
        case .ownReadWatermark(let v)?: return try UUID(wireBytes: v.roomID)
        case .conversationState(let v)?: return try UUID(wireBytes: v.roomID)
        case .directRoomProfile(let v)?: return try UUID(wireBytes: v.roomID)
        case .timelineActivity(let v)?: return try UUID(wireBytes: v.roomID)
        case .directSendingCapability(let v)?: return try UUID(wireBytes: v.roomID)
        case .relationship?, .userBlock?, .strangerMessagePermission?, .userAddPermission?,
             .liveActivityPreferences?, .readReceiptPreferences?, .favoriteSnapshot?,
             .contactAlias?, .profileInvalidation?:
            return nil
        case nil:
            throw RealtimeWireCodecError.invalidPayload
        }
    }

    /// Whether this personal sync mutation closes/removes its folded Snapshot V3 state row.
    var representsSnapshotAbsence: Bool {
        switch kind {
        case .relationship(let v)?:
            return v.state == .none
        case .userBlock(let v)?:
            return !v.isBlocked
        case .favoriteSnapshot(let v)?:
            return !v.hasSnapshot
        default:
            return false
        }
    }

    /// Single-source-of-truth Snapshot V3 `(projectionKind, entityKey)` derivation shared by Server and Client.
    /// Note: `"membership"` variants fold into `projectionKind == "room"` in Snapshot V3.
    func snapshotProjectionKey(sourceEventID: EventID) throws -> SnapshotProjectionKey {
        switch kind {
        case .groupCreated(let v)?:
            return try SnapshotProjectionKey(projectionKind: "room", entityKey: RoomID(wireBytes: v.roomID).rawValue)
        case .membershipChanged(let v)?:
            return try SnapshotProjectionKey(projectionKind: "room", entityKey: RoomID(wireBytes: v.roomID).rawValue)
        case .ownershipTransferred(let v)?:
            return try SnapshotProjectionKey(projectionKind: "room", entityKey: RoomID(wireBytes: v.roomID).rawValue)
        case .groupDissolved(let v)?:
            return try SnapshotProjectionKey(projectionKind: "room", entityKey: RoomID(wireBytes: v.roomID).rawValue)
        case .roomHead(let v)?:
            return try SnapshotProjectionKey(projectionKind: "room_head", entityKey: RoomID(wireBytes: v.roomID).rawValue)
        case .relationship(let v)?:
            return try SnapshotProjectionKey(projectionKind: "relationship", entityKey: UserID(wireBytes: v.targetUserID).rawValue)
        case .userBlock(let v)?:
            return try SnapshotProjectionKey(projectionKind: "user_block", entityKey: UserID(wireBytes: v.targetUserID).rawValue)
        case .strangerMessagePermission?:
            return try SnapshotProjectionKey(projectionKind: "stranger_message_permission", entityKey: "singleton")
        case .userAddPermission?:
            return try SnapshotProjectionKey(projectionKind: "user_add_permission", entityKey: "singleton")
        case .liveActivityPreferences?:
            return try SnapshotProjectionKey(projectionKind: "live_activity_preferences", entityKey: "singleton")
        case .readReceiptPreferences?:
            return try SnapshotProjectionKey(projectionKind: "read_receipt_preferences", entityKey: "singleton")
        case .directReadReceipt(let v)?:
            return try SnapshotProjectionKey(
                projectionKind: "direct_read_receipt",
                entityKey: UUID(wireBytes: v.roomID).uuidString.lowercased()
            )
        case .ownReadWatermark(let v)?:
            return try SnapshotProjectionKey(
                projectionKind: "own_read_watermark",
                entityKey: UUID(wireBytes: v.roomID).uuidString.lowercased()
            )
        case .conversationState(let v)?:
            return try SnapshotProjectionKey(projectionKind: "conversation_state", entityKey: RoomID(wireBytes: v.roomID).rawValue)
        case .favoriteSnapshot(let v)?:
            return try SnapshotProjectionKey(projectionKind: "favorite_snapshot", entityKey: UUID(wireBytes: v.id).uuidString)
        case .contactAlias(let v)?:
            return try SnapshotProjectionKey(projectionKind: "contact_alias", entityKey: UserID(wireBytes: v.targetUserID).rawValue)
        case .directRoomProfile(let v)?:
            return try SnapshotProjectionKey(projectionKind: "direct_room_profile", entityKey: RoomID(wireBytes: v.roomID).rawValue)
        case .timelineActivity?:
            return try SnapshotProjectionKey(projectionKind: "timeline_activity", entityKey: sourceEventID.rawValue)
        case .directSendingCapability(let v)?:
            return try SnapshotProjectionKey(projectionKind: "direct_sending_capability", entityKey: RoomID(wireBytes: v.roomID).rawValue)
        case .profileInvalidation(let v)?:
            return try SnapshotProjectionKey(projectionKind: "profile_invalidation", entityKey: UserID(wireBytes: v.userID).rawValue)
        case .directReadReceiptCandidate?, nil:
            throw RealtimeWireCodecError.invalidPayload
        }
    }

    var snapshotViewerMembership: IMSnapshotViewerMembership? {
        switch kind {
        case .groupCreated(let v)?: v.hasSnapshotViewer ? v.snapshotViewer : nil
        case .membershipChanged(let v)?: v.hasSnapshotViewer ? v.snapshotViewer : nil
        case .ownershipTransferred(let v)?: v.hasSnapshotViewer ? v.snapshotViewer : nil
        case .groupDissolved(let v)?: v.hasSnapshotViewer ? v.snapshotViewer : nil
        default: nil
        }
    }

    func withSnapshotViewerMembership(_ viewer: IMSnapshotViewerMembership?) -> IMPersonalSyncPayload {
        var copy = self
        switch copy.kind {
        case .groupCreated(var v)?:
            if let viewer { v.snapshotViewer = viewer } else { v.clearSnapshotViewer() }
            copy.groupCreated = v
        case .membershipChanged(var v)?:
            if let viewer { v.snapshotViewer = viewer } else { v.clearSnapshotViewer() }
            copy.membershipChanged = v
        case .ownershipTransferred(var v)?:
            if let viewer { v.snapshotViewer = viewer } else { v.clearSnapshotViewer() }
            copy.ownershipTransferred = v
        case .groupDissolved(var v)?:
            if let viewer { v.snapshotViewer = viewer } else { v.clearSnapshotViewer() }
            copy.groupDissolved = v
        default:
            break
        }
        return copy
    }
}
