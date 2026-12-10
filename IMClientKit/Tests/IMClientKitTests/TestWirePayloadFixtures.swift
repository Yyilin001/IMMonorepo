import Foundation
import IMCore
import IMRealtimeProtocol
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

// MARK: - Test Binary Wire & Projection Payload Fixtures (Protocol 57)

private func testNonNull(_ raw: Any?) -> Any? {
    guard let raw, !(raw is NSNull) else { return nil }
    return raw
}

func testUUIDWireBytes(_ raw: Any?) -> Data {
    guard let raw = testNonNull(raw) else { return Data() }
    if let data = raw as? Data { return data }
    if let uuid = raw as? UUID { return uuid.wireBytes }
    if let dict = raw as? [String: Any], let inner = dict["rawValue"] {
        return testUUIDWireBytes(inner)
    }
    if let str = raw as? String {
        if let uuid = UUID(uuidString: str) { return uuid.wireBytes }
        return Data(str.utf8)
    }
    return Data()
}

func testHexBytes(_ raw: Any?) -> Data? {
    guard let raw else { return nil }
    if let data = raw as? Data { return data }
    guard let hex = raw as? String else { return Data() }
    guard hex.count.isMultiple(of: 2) else { return Data(hex.utf8) }
    var out = Data()
    out.reserveCapacity(hex.count / 2)
    var idx = hex.startIndex
    while idx < hex.endIndex {
        let next = hex.index(idx, offsetBy: 2)
        guard let byte = UInt8(hex[idx..<next], radix: 16) else { return Data(hex.utf8) }
        out.append(byte)
        idx = next
    }
    return out
}

private func testUInt64(_ raw: Any?) -> UInt64? {
    guard let raw else { return nil }
    if let v = raw as? UInt64 { return v }
    if let v = raw as? Int { return v >= 0 ? UInt64(v) : UInt64(bitPattern: Int64(v)) }
    if let v = raw as? Int64 { return v >= 0 ? UInt64(v) : UInt64(bitPattern: v) }
    if let v = raw as? UInt { return UInt64(v) }
    if let v = raw as? UInt32 { return UInt64(v) }
    if let v = raw as? NSNumber { return v.uint64Value }
    return nil
}

private func testInt64(_ raw: Any?) -> Int64? {
    guard let raw else { return nil }
    if let v = raw as? Int64 { return v }
    if let v = raw as? Int { return Int64(v) }
    if let v = raw as? UInt64 { return Int64(bitPattern: v) }
    if let v = raw as? Int32 { return Int64(v) }
    if let v = raw as? NSNumber { return v.int64Value }
    return nil
}

private func testInt32(_ raw: Any?) -> Int32? {
    guard let raw else { return nil }
    if let v = raw as? Int32 { return v }
    if let v = raw as? Int { return Int32(clamping: v) }
    if let v = raw as? Int64 { return Int32(clamping: v) }
    if let v = raw as? NSNumber { return v.int32Value }
    return nil
}

private func testUInt32(_ raw: Any?) -> UInt32? {
    guard let raw else { return nil }
    if let v = raw as? UInt32 { return v }
    if let v = raw as? Int { return v >= 0 ? UInt32(clamping: v) : UInt32.max }
    if let v = raw as? UInt64 { return UInt32(clamping: v) }
    if let v = raw as? NSNumber { return v.uint32Value }
    return nil
}

private func testBool(_ raw: Any?) -> Bool? {
    guard let raw else { return nil }
    if let v = raw as? Bool { return v }
    if let v = raw as? NSNumber { return v.boolValue }
    return nil
}

private func testCapacityClass(_ raw: Any?) -> IMGroupCapacityClass {
    guard let str = raw as? String else { return .standard }
    switch str {
    case "standard": return .standard
    case "large": return .large
    default: return .UNRECOGNIZED(999)
    }
}

private func testMembershipAction(_ raw: Any?) -> IMMembershipChangeAction {
    guard let str = raw as? String else { return .unspecified }
    switch str {
    case "add", "added": return .add
    case "remove", "removed", "leave", "left": return .remove
    default: return .UNRECOGNIZED(999)
    }
}

private func testRole(_ raw: Any?) -> IMRoomMembershipRole {
    guard let str = raw as? String else { return .unspecified }
    switch str {
    case "owner": return .owner
    case "admin": return .admin
    case "member": return .member
    default: return .UNRECOGNIZED(999)
    }
}

private func testPermission(_ raw: String) -> IMGroupPermissionKind {
    if let kind = GroupPermission(rawValue: raw) {
        return RealtimeWirePrimitivesCodec.encode(permission: kind)
    }
    return .UNRECOGNIZED(999)
}

private func testMessageEntity(_ dict: [String: Any]) -> IMMessageEntity {
    var e = IMMessageEntity()
    if let v = testUInt32(dict["offset_utf16"] ?? dict["offsetUTF16"]) { e.offsetUtf16 = v }
    if let v = testUInt32(dict["length_utf16"] ?? dict["lengthUTF16"]) { e.lengthUtf16 = v }
    if let kind = dict["kind"] as? String {
        switch kind {
        case "bold": e.kind = .bold
        case "italic": e.kind = .italic
        case "underline": e.kind = .underline
        case "strikethrough": e.kind = .strikethrough
        case "spoiler": e.kind = .spoiler
        case "code": e.kind = .code
        case "preformatted": e.kind = .preformatted
        case "link": e.kind = .link
        default: e.kind = .UNRECOGNIZED(999)
        }
    }
    if let url = (dict["link_url"] ?? dict["url"]) as? String {
        e.linkURL = url
    }
    return e
}

private func testMessageEntities(_ raw: Any?) -> [IMMessageEntity] {
    if let entities = raw as? [MessageEntity] {
        return (try? entities.map { try RealtimeWirePrimitivesCodec.encode(entity: $0) }) ?? []
    }
    if let dicts = raw as? [[String: Any]] {
        return dicts.map(testMessageEntity)
    }
    return []
}

private func testMediaPresentation(_ dict: [String: Any]) -> IMMediaPresentation {
    var mp = IMMediaPresentation()
    mp.mediaID = testUUIDWireBytes(dict["media_id"] ?? dict["mediaID"])
    if let kind = dict["kind"] as? String {
        switch kind {
        case "image": mp.kind = .image
        case "animated_image", "animatedImage": mp.kind = .animatedImage
        case "video": mp.kind = .video
        case "audio": mp.kind = .audio
        case "file": mp.kind = .file
        default: mp.kind = .UNRECOGNIZED(999)
        }
    }
    if let ct = (dict["content_type"] ?? dict["contentType"]) as? String { mp.contentType = ct }
    if let bc = testInt64(dict["byte_count"] ?? dict["byteCount"]) { mp.byteCount = bc }
    if let descriptor = (dict["resource_descriptor"] ?? dict["resourceDescriptor"]) as? ResourceDescriptor,
       let encoded = try? RealtimeWirePrimitivesCodec.encode(resourceDescriptor: descriptor) {
        mp.resourceDescriptor = encoded
    } else if let desc = (dict["resource_descriptor"] ?? dict["resourceDescriptor"]) as? [String: Any] {
        if let jsonData = try? JSONSerialization.data(withJSONObject: desc),
           let decoded = try? JSONDecoder().decode(ResourceDescriptor.self, from: jsonData),
           let encoded = try? RealtimeWirePrimitivesCodec.encode(resourceDescriptor: decoded) {
            mp.resourceDescriptor = encoded
            return mp
        }
        var rd = IMRoomResourceDescriptor()
        if let key = desc["key"] as? [String: Any] {
            rd.mediaID = testUUIDWireBytes(key["mediaID"] ?? key["media_id"])
            if let home = key["home"] as? [String: Any] {
                if let roomObj = home["room"] as? [String: Any], let r = roomObj["_0"] {
                    rd.roomID = testUUIDWireBytes(r)
                } else if let r = home["room_id"] ?? home["room"] {
                    rd.roomID = testUUIDWireBytes(r)
                } else if let accObj = home["account"] as? [String: Any], let a = accObj["_0"] {
                    rd.accountID = testUUIDWireBytes(a)
                } else if let a = home["account_id"] ?? home["account"] {
                    rd.accountID = testUUIDWireBytes(a)
                }
            }
        } else {
            rd.mediaID = testUUIDWireBytes(desc["media_id"] ?? desc["mediaID"] ?? dict["media_id"])
            if let r = desc["room_id"] ?? desc["roomID"] { rd.roomID = testUUIDWireBytes(r) }
            if let a = desc["account_id"] ?? desc["accountID"] { rd.accountID = testUUIDWireBytes(a) }
        }
        if let rev = testInt64(desc["revision"]) { rd.revision = rev }
        if let dn = (desc["displayName"] ?? desc["display_name"]) as? String { rd.displayName = dn }
        else if let dnDict = desc["displayName"] as? [String: Any], let val = dnDict["value"] as? String { rd.displayName = val }
        if let ct = (desc["contentType"] ?? desc["content_type"]) as? String { rd.contentType = ct }
        if let bc = testInt64(desc["byteCount"] ?? desc["byte_count"]) { rd.byteCount = bc }
        if let cs = (desc["checksum"] as? [String: Any])?["value"] ?? desc["checksum"] ?? desc["sha256_checksum"],
           let csBytes = testHexBytes(cs) {
            rd.sha256Checksum = csBytes
        }
        if let state = desc["state"] as? String {
            switch state {
            case "pending": rd.state = .pending
            case "verifying": rd.state = .verifying
            case "scanning": rd.state = .scanning
            case "processing": rd.state = .processing
            case "ready": rd.state = .ready
            case "rejected": rd.state = .rejected
            case "deletion_pending", "deletionPending": rd.state = .deletionPending
            case "deleted": rd.state = .deleted
            default: rd.state = .UNRECOGNIZED(999)
            }
        } else {
            rd.state = .ready
        }
        if let pw = testInt32(desc["pixelWidth"] ?? desc["pixel_width"]) { rd.pixelWidth = pw }
        if let ph = testInt32(desc["pixelHeight"] ?? desc["pixel_height"]) { rd.pixelHeight = ph }
        if let dur = testInt64(desc["durationMilliseconds"] ?? desc["duration_ms"]) { rd.durationMs = dur }
        mp.resourceDescriptor = rd
    }
    return mp
}

private func testAcceptedMessagePayload(_ dict: [String: Any]) -> IMRoomMessageAcceptedPayload {
    var m = IMRoomMessageAcceptedPayload()
    m.roomID = testUUIDWireBytes(dict["room_id"])
    m.messageID = testUUIDWireBytes(dict["message_id"])
    if let seq = testUInt64(dict["room_sequence"]) { m.roomSequence = seq }
    if let tseq = testUInt64(dict["timeline_sequence"]) { m.timelineSequence = tseq }
    else if let seq = testUInt64(dict["room_sequence"]) { m.timelineSequence = seq }
    if let rev = testUInt64(dict["message_revision"]) { m.messageRevision = rev }
    else { m.messageRevision = 1 }
    m.senderUserID = testUUIDWireBytes(dict["sender_user_id"])
    m.text = (dict["text"] as? String) ?? ""
    if let mids = dict["media_ids"] as? [Any] {
        m.mediaIds = mids.map(testUUIDWireBytes)
    }
    if let mps = dict["media_presentations"] as? [[String: Any]] {
        m.mediaPresentations = mps.map(testMediaPresentation)
    }
    if let mentions = (dict["mention_user_ids"] ?? dict["mentioned_user_ids"]) as? [Any] {
        m.mentionUserIds = mentions.map(testUUIDWireBytes)
    }
    if let everyone = testBool(dict["mentions_everyone"] ?? dict["mention_everyone"]) {
        m.mentionsEveryone = everyone
    }
    m.entities = testMessageEntities(dict["entities"])
    if let reply = testNonNull(dict["reply_to_message_id"]) { m.replyToMessageID = testUUIDWireBytes(reply) }
    if let fwdMsg = testNonNull(dict["forwarded_from_message_id"]) { m.forwardedFromMessageID = testUUIDWireBytes(fwdMsg) }
    if let fwdUsr = testNonNull(dict["forwarded_from_user_id"]) { m.forwardedFromUserID = testUUIDWireBytes(fwdUsr) }
    if let ts = testInt64(dict["server_created_at_ms"]) { m.serverCreatedAtMs = ts }
    if let w = testBool(dict["is_withdrawn"]) { m.isWithdrawn = w }
    return m
}

private func testSnapshotViewer(_ dict: [String: Any]) -> IMSnapshotViewerMembership? {
    let hasRev = dict["viewer_membership_revision"] != nil
    let hasSrc = dict["viewer_membership_source_event_id"] != nil
    let hasMem = dict["viewer_is_member"] != nil
    guard hasRev || hasSrc || hasMem else { return nil }
    var v = IMSnapshotViewerMembership()
    if let rev = testUInt64(dict["viewer_membership_revision"]) { v.viewerMembershipRevision = rev }
    if let src = dict["viewer_membership_source_event_id"] { v.viewerMembershipSourceEventID = testUUIDWireBytes(src) }
    if let mem = testBool(dict["viewer_is_member"]) { v.viewerIsMember = mem }
    return v
}

private func testGroupCreatedPayload(_ dict: [String: Any]) -> IMGroupCreatedPayload {
    var p = IMGroupCreatedPayload()
    p.roomID = testUUIDWireBytes(dict["room_id"])
    p.ownerUserID = testUUIDWireBytes(dict["owner_user_id"])
    p.title = (dict["title"] as? String) ?? ""
    p.capacityClass = testCapacityClass(dict["capacity_class"])
    if let rev = testUInt64(dict["membership_revision"]) { p.membershipRevision = rev }
    if let ts = testInt64(dict["created_at_ms"] ?? dict["server_created_at_ms"]) { p.createdAtMs = ts }
    if let viewer = testSnapshotViewer(dict) { p.snapshotViewer = viewer }
    return p
}

private func testGroupMembershipChangedPayload(_ dict: [String: Any]) -> IMGroupMembershipChangedPayload {
    var p = IMGroupMembershipChangedPayload()
    p.roomID = testUUIDWireBytes(dict["room_id"])
    p.action = testMembershipAction(dict["action"])
    p.targetUserID = testUUIDWireBytes(dict["target_user_id"])
    if let rev = testUInt64(dict["membership_revision"]) { p.membershipRevision = rev }
    p.ownerUserID = testUUIDWireBytes(dict["owner_user_id"])
    p.title = (dict["title"] as? String) ?? ""
    p.capacityClass = testCapacityClass(dict["capacity_class"])
    if let ts = testInt64(dict["created_at_ms"] ?? dict["server_created_at_ms"]) { p.createdAtMs = ts }
    if let seq = testUInt64(dict["room_sequence"]) { p.roomSequence = seq }
    if let actor = testNonNull(dict["actor_user_id"]) { p.actorUserID = testUUIDWireBytes(actor) }
    if let sts = testInt64(dict["server_created_at_ms"]) { p.serverCreatedAtMs = sts }
    if let reason = dict["moderation_reason_code"] as? String { p.moderationReasonCode = reason }
    if let viewer = testSnapshotViewer(dict) { p.snapshotViewer = viewer }
    return p
}

private func testGroupOwnershipTransferredPayload(_ dict: [String: Any]) -> IMGroupOwnershipTransferredPayload {
    var p = IMGroupOwnershipTransferredPayload()
    p.roomID = testUUIDWireBytes(dict["room_id"])
    p.actorUserID = testUUIDWireBytes(dict["actor_user_id"] ?? dict["previous_owner_user_id"])
    p.previousOwnerUserID = testUUIDWireBytes(dict["previous_owner_user_id"] ?? dict["actor_user_id"])
    p.ownerUserID = testUUIDWireBytes(dict["owner_user_id"] ?? dict["new_owner_user_id"])
    if let rev = testUInt64(dict["membership_revision"]) { p.membershipRevision = rev }
    p.title = (dict["title"] as? String) ?? ""
    p.capacityClass = testCapacityClass(dict["capacity_class"])
    if let ts = testInt64(dict["created_at_ms"] ?? dict["server_created_at_ms"]) { p.createdAtMs = ts }
    if let seq = testUInt64(dict["room_sequence"]) { p.roomSequence = seq }
    if let sts = testInt64(dict["server_created_at_ms"]) { p.serverCreatedAtMs = sts }
    if let viewer = testSnapshotViewer(dict) { p.snapshotViewer = viewer }
    return p
}

private func testGroupDissolvedPayload(_ dict: [String: Any]) -> IMGroupDissolvedPayload {
    var p = IMGroupDissolvedPayload()
    p.roomID = testUUIDWireBytes(dict["room_id"])
    if let actor = dict["actor_user_id"] { p.actorUserID = testUUIDWireBytes(actor) }
    if let prev = dict["previous_owner_user_id"] { p.previousOwnerUserID = testUUIDWireBytes(prev) }
    p.ownerUserID = testUUIDWireBytes(dict["owner_user_id"] ?? dict["actor_user_id"])
    if let rev = testUInt64(dict["membership_revision"]) { p.membershipRevision = rev }
    p.title = (dict["title"] as? String) ?? ""
    p.capacityClass = testCapacityClass(dict["capacity_class"])
    if let ts = testInt64(dict["created_at_ms"] ?? dict["server_created_at_ms"]) { p.createdAtMs = ts }
    if let seq = testUInt64(dict["room_sequence"]) { p.roomSequence = seq }
    if let sts = testInt64(dict["server_created_at_ms"]) { p.serverCreatedAtMs = sts }
    if let viewer = testSnapshotViewer(dict) { p.snapshotViewer = viewer }
    return p
}

func testRoomEventPayload(_ dict: [String: Any]) throws -> IMRoomEventPayload {
    var payload = IMRoomEventPayload()
    let eventType = (dict["event_type"] as? String) ?? ""
    switch eventType {
    case "message.accepted":
        payload.messageAccepted = testAcceptedMessagePayload(dict)
    case "message.edited":
        var e = IMRoomMessageEditedPayload()
        e.roomID = testUUIDWireBytes(dict["room_id"])
        if let seq = testUInt64(dict["room_sequence"]) { e.roomSequence = seq }
        e.messageID = testUUIDWireBytes(dict["message_id"])
        if let rev = testUInt64(dict["message_revision"]) { e.messageRevision = rev }
        e.text = (dict["text"] as? String) ?? ""
        e.entities = testMessageEntities(dict["entities"])
        if let actor = dict["actor_user_id"] { e.actorUserID = testUUIDWireBytes(actor) }
        if let ts = testInt64(dict["server_created_at_ms"]) { e.serverCreatedAtMs = ts }
        if let rep = dict["replacement"] as? [String: Any] {
            var r = IMRoomMessageEditReplacement()
            r.schemaVersion = testUInt32(rep["schema_version"] ?? rep["schemaVersion"]) ?? 1
            if let acc = rep["accepted"] as? [String: Any] {
                r.acceptedEventID = testUUIDWireBytes(acc["event_id"] ?? acc["eventID"])
                if let mrev = testUInt64(acc["membership_revision"] ?? acc["membershipRevision"]) {
                    r.acceptedMembershipRevision = mrev
                }
            } else {
                if let ev = rep["accepted_event_id"] { r.acceptedEventID = testUUIDWireBytes(ev) }
                if let mrev = testUInt64(rep["accepted_membership_revision"]) { r.acceptedMembershipRevision = mrev }
            }
            if let state = rep["state"] as? [String: Any] {
                r.state = testAcceptedMessagePayload(state)
            }
            e.replacement = r
        }
        payload.messageEdited = e
    case "message.withdrawn", "message.redacted":
        var t = IMRoomMessageTombstonePayload()
        t.kind = eventType == "message.withdrawn" ? .withdrawn : .redacted
        t.roomID = testUUIDWireBytes(dict["room_id"])
        if let seq = testUInt64(dict["room_sequence"]) { t.roomSequence = seq }
        t.messageID = testUUIDWireBytes(dict["message_id"])
        if let rev = testUInt64(dict["message_revision"]) { t.messageRevision = rev }
        if let actor = dict["actor_user_id"] { t.actorUserID = testUUIDWireBytes(actor) }
        if let ts = testInt64(dict["server_created_at_ms"]) { t.serverCreatedAtMs = ts }
        payload.messageTombstone = t
    case "member.muted":
        var m = IMRoomMemberMutedPayload()
        m.roomID = testUUIDWireBytes(dict["room_id"])
        if let seq = testUInt64(dict["room_sequence"]) { m.roomSequence = seq }
        m.actorUserID = testUUIDWireBytes(dict["actor_user_id"])
        m.targetUserID = testUUIDWireBytes(dict["target_user_id"])
        if let until = testInt64(dict["mute_until_ms"]) { m.muteUntilMs = until }
        if let ts = testInt64(dict["server_created_at_ms"]) { m.serverCreatedAtMs = ts }
        payload.memberMuted = m
    case "room.frozen", "room.unfrozen":
        var f = IMRoomFreezeChangedPayload()
        f.roomID = testUUIDWireBytes(dict["room_id"])
        if let seq = testUInt64(dict["room_sequence"]) { f.roomSequence = seq }
        f.isFrozen = testBool(dict["is_frozen"]) ?? (eventType == "room.frozen")
        f.actorUserID = testUUIDWireBytes(dict["actor_user_id"])
        if let ts = testInt64(dict["server_created_at_ms"]) { f.serverCreatedAtMs = ts }
        payload.roomFreezeChanged = f
    case "message.pinned_changed":
        var p = IMRoomPinnedMessageChangedPayload()
        p.roomID = testUUIDWireBytes(dict["room_id"])
        p.messageID = testUUIDWireBytes(dict["message_id"])
        p.isPinned = testBool(dict["is_pinned"]) ?? false
        if let actor = dict["actor_user_id"] { p.actorUserID = testUUIDWireBytes(actor) }
        if let seq = testUInt64(dict["room_sequence"]) { p.roomSequence = seq }
        if let ts = testInt64(dict["server_created_at_ms"]) { p.serverCreatedAtMs = ts }
        payload.pinnedMessageChanged = p
    case "group.announcement_changed":
        var a = IMRoomAnnouncementChangedPayload()
        a.roomID = testUUIDWireBytes(dict["room_id"])
        a.body = (dict["body"] as? String) ?? ""
        if let rev = testUInt64(dict["revision"]) { a.revision = rev }
        if let actor = dict["actor_user_id"] { a.actorUserID = testUUIDWireBytes(actor) }
        if let seq = testUInt64(dict["room_sequence"]) { a.roomSequence = seq }
        if let ts = testInt64(dict["server_created_at_ms"]) { a.serverCreatedAtMs = ts }
        payload.announcementChanged = a
    case "group.role_permissions_changed":
        var r = IMRoomRolePermissionsChangedPayload()
        r.roomID = testUUIDWireBytes(dict["room_id"])
        r.role = testRole(dict["role"])
        if let perms = dict["permissions"] as? [String] {
            r.permissions = perms.map(testPermission)
        }
        if let rev = testUInt64(dict["revision"]) { r.revision = rev }
        if let actor = dict["actor_user_id"] { r.actorUserID = testUUIDWireBytes(actor) }
        if let seq = testUInt64(dict["room_sequence"]) { r.roomSequence = seq }
        if let ts = testInt64(dict["server_created_at_ms"]) { r.serverCreatedAtMs = ts }
        payload.rolePermissionsChanged = r
    case "group.member_role_changed":
        var r = IMRoomMemberRoleChangedPayload()
        r.roomID = testUUIDWireBytes(dict["room_id"])
        r.targetUserID = testUUIDWireBytes(dict["target_user_id"])
        r.role = testRole(dict["role"])
        if let rev = testUInt64(dict["membership_revision"]) { r.membershipRevision = rev }
        if let actor = dict["actor_user_id"] { r.actorUserID = testUUIDWireBytes(actor) }
        if let seq = testUInt64(dict["room_sequence"]) { r.roomSequence = seq }
        if let ts = testInt64(dict["server_created_at_ms"]) { r.serverCreatedAtMs = ts }
        payload.memberRoleChanged = r
    case "group.avatar_changed":
        var a = IMRoomGroupAvatarChangedPayload()
        a.roomID = testUUIDWireBytes(dict["room_id"])
        if let rev = testUInt64(dict["revision"]) { a.revision = rev }
        if let seq = testUInt64(dict["room_sequence"]) { a.roomSequence = seq }
        if let ts = testInt64(dict["server_created_at_ms"]) { a.serverCreatedAtMs = ts }
        payload.groupAvatarChanged = a
    case "group.nickname_changed":
        var n = IMRoomGroupNicknameChangedPayload()
        n.roomID = testUUIDWireBytes(dict["room_id"])
        n.targetUserID = testUUIDWireBytes(dict["target_user_id"])
        if let rev = testUInt64(dict["revision"]) { n.revision = rev }
        if let seq = testUInt64(dict["room_sequence"]) { n.roomSequence = seq }
        if let ts = testInt64(dict["server_created_at_ms"]) { n.serverCreatedAtMs = ts }
        payload.groupNicknameChanged = n
    case "room.created":
        payload.groupCreated = testGroupCreatedPayload(dict)
    case "membership_changed", "member.removed_by_moderator":
        payload.membershipChanged = testGroupMembershipChangedPayload(dict)
    case "group.ownership_transferred":
        payload.ownershipTransferred = testGroupOwnershipTransferredPayload(dict)
    case "group.dissolved":
        payload.groupDissolved = testGroupDissolvedPayload(dict)
    default:
        break
    }
    return payload
}

func testRoomEventPayloadData(_ dict: [String: Any]) throws -> Data {
    try testRoomEventPayload(dict).serializedDeterministicData()
}

func testFavoriteSnapshotPayload(_ change: FavoriteSnapshotChange) throws -> IMPersonalSyncPayload {
    var f = IMPersonalFavoriteSnapshotChangePayload()
    f.id = change.id.wireBytes
    if let snap = change.snapshot {
        f.snapshot = try RealtimeWirePrimitivesCodec.encode(favoriteSnapshot: snap)
    }
    var payload = IMPersonalSyncPayload()
    payload.favoriteSnapshot = f
    return payload
}

func testFavoriteSnapshotPayloadData(_ change: FavoriteSnapshotChange) throws -> Data {
    try testFavoriteSnapshotPayload(change).serializedDeterministicData()
}

func testPersonalSyncPayload(projectionKind: String, _ dict: [String: Any]) throws -> IMPersonalSyncPayload {
    var payload = IMPersonalSyncPayload()
    let eventType = dict["event_type"] as? String
    switch projectionKind {
    case "room", "membership":
        switch eventType {
        case "room.created":
            payload.groupCreated = testGroupCreatedPayload(dict)
        case "group.ownership_transferred":
            payload.ownershipTransferred = testGroupOwnershipTransferredPayload(dict)
        case "group.dissolved":
            payload.groupDissolved = testGroupDissolvedPayload(dict)
        case "membership_changed", "member.removed_by_moderator":
            payload.membershipChanged = testGroupMembershipChangedPayload(dict)
        default:
            if dict["action"] != nil || projectionKind == "membership" {
                payload.membershipChanged = testGroupMembershipChangedPayload(dict)
            } else {
                payload.groupCreated = testGroupCreatedPayload(dict)
            }
        }
    case "room_head":
        var h = IMPersonalRoomHeadPayload()
        h.roomID = testUUIDWireBytes(dict["room_id"])
        if let seq = testUInt64(dict["room_sequence"]) { h.roomSequence = seq }
        if let rev = testUInt64(dict["membership_revision"]) { h.membershipRevision = rev }
        if let mid = testNonNull(dict["message_id"]) { h.messageID = testUUIDWireBytes(mid) }
        if let sid = testNonNull(dict["sender_user_id"]) { h.senderUserID = testUUIDWireBytes(sid) }
        if let mention = testBool(dict["is_mention"]) { h.isMention = mention }
        payload.roomHead = h
    case "relationship":
        var r = IMPersonalRelationshipPayload()
        r.targetUserID = testUUIDWireBytes(dict["target_user_id"])
        if let st = dict["state"] as? String {
            switch st {
            case "none": r.state = .none
            case "pending": r.state = .pending
            case "accepted": r.state = .accepted
            default: r.state = .UNRECOGNIZED(999)
            }
        }
        if let req = testNonNull(dict["requested_by_user_id"]) { r.requestedByUserID = testUUIDWireBytes(req) }
        if let ts = testInt64(dict["updated_at_ms"]) { r.updatedAtMs = ts }
        payload.relationship = r
    case "user_block":
        var b = IMPersonalUserBlockPayload()
        b.targetUserID = testUUIDWireBytes(dict["target_user_id"])
        if let handle = dict["target_handle"] as? String { b.targetHandle = handle }
        if let blocked = testBool(dict["is_blocked"]) { b.isBlocked = blocked }
        if let ts = testInt64(dict["updated_at_ms"]) { b.updatedAtMs = ts }
        payload.userBlock = b
    case "stranger_message_permission":
        var p = IMPersonalStrangerMessagePermissionPayload()
        if let allow = testBool(dict["allows_stranger_messages"]) { p.allowsStrangerMessages = allow }
        else if let perm = dict["permission"] as? String { p.allowsStrangerMessages = (perm == "allow") }
        if let rev = testUInt64(dict["revision"]) { p.revision = rev }
        else { p.revision = 1 }
        if let ts = testInt64(dict["updated_at_ms"]) { p.updatedAtMs = ts }
        payload.strangerMessagePermission = p
    case "user_add_permission":
        var p = IMPersonalUserAddPermissionPayload()
        if let allow = testBool(dict["allows_being_added"]) { p.allowsBeingAdded = allow }
        else if let perm = dict["permission"] as? String { p.allowsBeingAdded = (perm == "allow") }
        if let rev = testUInt64(dict["revision"]) { p.revision = rev }
        else { p.revision = 1 }
        if let ts = testInt64(dict["updated_at_ms"]) { p.updatedAtMs = ts }
        payload.userAddPermission = p
    case "live_activity_preferences":
        var p = IMPersonalLiveActivityPreferencesPayload()
        if let op = testBool(dict["allows_online_presence"]) { p.allowsOnlinePresence = op }
        if let ti = testBool(dict["allows_typing_indicators"]) { p.allowsTypingIndicators = ti }
        if let rev = testUInt64(dict["revision"]) { p.revision = rev }
        else { p.revision = 1 }
        if let ts = testInt64(dict["updated_at_ms"]) { p.updatedAtMs = ts }
        payload.liveActivityPreferences = p
    case "read_receipt_preferences":
        var p = IMPersonalReadReceiptPreferencesPayload()
        if let rev = testUInt64(dict["preference_revision"] ?? dict["revision"]) { p.preferenceRevision = rev }
        else { p.preferenceRevision = 1 }
        if let dr = testBool(dict["allows_direct_read_receipts"]) { p.allowsDirectReadReceipts = dr }
        if let gr = testBool(dict["allows_group_read_receipts"]) { p.allowsGroupReadReceipts = gr }
        if let ts = testInt64(dict["updated_at_ms"]) { p.updatedAtMs = ts }
        payload.readReceiptPreferences = p
    case "direct_read_receipt":
        var r = IMPersonalDirectReadReceiptPayload()
        r.roomID = testUUIDWireBytes(dict["room_id"])
        r.readerUserID = testUUIDWireBytes(dict["reader_user_id"] ?? dict["user_id"])
        if let seq = testUInt64(dict["read_through_room_sequence"]) { r.readThroughRoomSequence = seq }
        if let ts = testInt64(dict["recorded_at_ms"]) { r.recordedAtMs = ts }
        r.isVisible = testBool(dict["is_visible"]) ?? true
        if let rrev = testUInt64(dict["reader_preference_revision"]) { r.readerPreferenceRevision = rrev }
        if let vrev = testUInt64(dict["viewer_preference_revision"]) { r.viewerPreferenceRevision = vrev }
        payload.directReadReceipt = r
    case "own_read_watermark":
        var w = IMPersonalOwnReadWatermarkPayload()
        w.roomID = testUUIDWireBytes(dict["room_id"])
        if let seq = testUInt64(dict["read_through_room_sequence"]) { w.readThroughRoomSequence = seq }
        if let ts = testInt64(dict["recorded_at_ms"]) { w.recordedAtMs = ts }
        payload.ownReadWatermark = w
    case "conversation_state":
        var c = IMPersonalConversationStatePayload()
        c.roomID = testUUIDWireBytes(dict["room_id"])
        if let pin = testBool(dict["is_pinned"]) { c.isPinned = pin }
        if let arch = testBool(dict["is_archived"]) { c.isArchived = arch }
        if let mute = testInt64(dict["mute_until_ms"]) { c.muteUntilMs = mute }
        if let rev = testUInt64(dict["revision"]) { c.revision = rev }
        else { c.revision = 1 }
        if let ts = testInt64(dict["updated_at_ms"]) { c.updatedAtMs = ts }
        payload.conversationState = c
    case "contact_alias":
        var a = IMPersonalContactAliasInvalidationPayload()
        a.targetUserID = testUUIDWireBytes(dict["target_user_id"])
        if let rev = testUInt64(dict["revision"]) { a.revision = rev }
        payload.contactAlias = a
    case "direct_room_profile":
        var d = IMPersonalDirectRoomProfilePayload()
        d.roomID = testUUIDWireBytes(dict["room_id"])
        d.targetUserID = testUUIDWireBytes(dict["target_user_id"])
        d.publicHandle = (dict["public_handle"] as? String) ?? ""
        d.displayName = (dict["display_name"] as? String) ?? ""
        if let kind = dict["account_kind"] as? String {
            switch kind {
            case "regular": d.accountKind = .regular
            case "system": d.accountKind = .system
            case "customer_support", "customerSupport": d.accountKind = .customerSupport
            default: d.accountKind = .UNRECOGNIZED(999)
            }
        } else {
            d.accountKind = .regular
        }
        if let rev = testUInt64(dict["revision"]) { d.revision = rev }
        else { d.revision = 1 }
        if let rts = testInt64(dict["room_created_at_ms"]) { d.roomCreatedAtMs = rts }
        if let uts = testInt64(dict["updated_at_ms"]) { d.updatedAtMs = uts }
        payload.directRoomProfile = d
    case "timeline_activity":
        var t = IMPersonalTimelineActivityPayload()
        if let kind = (dict["kind"] ?? dict["event_type"]) as? String {
            switch kind {
            case "direct_message_restricted": t.kind = .directMessageRestricted
            case "system_account_read_only": t.kind = .systemAccountReadOnly
            default: t.kind = .UNRECOGNIZED(999)
            }
        } else {
            t.kind = .directMessageRestricted
        }
        t.roomID = testUUIDWireBytes(dict["room_id"])
        if let seq = testUInt64(dict["timeline_sequence"]) { t.timelineSequence = seq }
        if let ts = testInt64(dict["server_created_at_ms"]) { t.serverCreatedAtMs = ts }
        payload.timelineActivity = t
    case "direct_sending_capability":
        var c = IMPersonalDirectSendingCapabilityPayload()
        c.roomID = testUUIDWireBytes(dict["room_id"])
        if let can = testBool(dict["can_send"]) { c.canSend = can }
        if let ver = testUInt64(dict["state_version"]) { c.stateVersion = ver }
        else { c.stateVersion = 1 }
        if let ts = testInt64(dict["updated_at_ms"]) { c.updatedAtMs = ts }
        payload.directSendingCapability = c
    case "profile_invalidation":
        var p = IMPersonalProfileInvalidationPayload()
        p.userID = testUUIDWireBytes(dict["user_id"])
        if let rev = testUInt64(dict["minimum_profile_revision"]) { p.minimumProfileRevision = rev }
        if let state = dict["profile_state"] as? String {
            switch state {
            case "active": p.profileState = .active
            case "suspended": p.profileState = .suspended
            case "deleted": p.profileState = .deleted
            case "hidden": p.profileState = .hidden
            default: p.profileState = .UNRECOGNIZED(999)
            }
        } else {
            p.profileState = .active
        }
        payload.profileInvalidation = p
    default:
        break
    }
    return payload
}

func testPersonalSyncPayloadData(projectionKind: String, _ dict: [String: Any]) throws -> Data {
    try testPersonalSyncPayload(projectionKind: projectionKind, dict).serializedDeterministicData()
}
