import Crypto
import Foundation
import IMCore

/// A durable invalidation floor, never nickname content or an authorization lease.
struct LocalGroupNicknameEffect {
    let sourceEventID: EventID
    let roomID: RoomID
    let userID: UserID
    let revision: Int64
    let roomSequence: Int64
    let updatedAtMilliseconds: Int64
    let digest: Data

    init(record: ClientSyncRecord, expectedRoomSequence: UInt64? = nil, expectedRoomID: RoomID? = nil) throws {
        do {
            guard record.projectionKind == "group_capability" else {
                throw ClientProjectionError.invalidMessagePayload
            }
            let envelope = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
            guard case .groupNicknameChanged(let wire)? = envelope.kind,
                  let revSigned = Int64(exactly: wire.revision),
                  let seqSigned = Int64(exactly: wire.roomSequence),
                  expectedRoomSequence == nil || expectedRoomSequence == wire.roomSequence
            else { throw ClientProjectionError.invalidMessagePayload }
            try self.init(
                sourceEventID: record.sourceEventID,
                roomID: RoomID(wireBytes: wire.roomID),
                userID: UserID(wireBytes: wire.targetUserID),
                revision: revSigned,
                roomSequence: seqSigned,
                updatedAtMilliseconds: wire.serverCreatedAtMs
            )
            guard expectedRoomID == nil || expectedRoomID == roomID else {
                throw ClientProjectionError.invalidMessagePayload
            }
        } catch { throw ClientProjectionError.invalidMessagePayload }
    }

    init(sourceEventID: EventID, roomID: RoomID, userID: UserID, revision: Int64, roomSequence: Int64, updatedAtMilliseconds: Int64) throws {
        guard roomID.uuidValue != nil, userID.uuidValue != nil, revision > 0, roomSequence > 0, updatedAtMilliseconds >= 0 else {
            throw ClientProjectionError.invalidMessagePayload
        }
        self.sourceEventID = sourceEventID; self.roomID = roomID; self.userID = userID; self.revision = revision
        self.roomSequence = roomSequence; self.updatedAtMilliseconds = updatedAtMilliseconds
        struct Canonical: Encodable {
            let version = 1
            let room: String; let user: String; let revision: Int64; let sequence: Int64; let updatedAt: Int64
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        digest = Data(SHA256.hash(data: try encoder.encode(Canonical(room: roomID.rawValue, user: userID.rawValue,
            revision: revision, sequence: roomSequence, updatedAt: updatedAtMilliseconds))))
    }
}

extension GRDBLocalSyncStore {
    static let groupNicknameInvalidationSchemaSQL = """
        CREATE TABLE group_nickname_invalidations (
            room_id TEXT NOT NULL, user_id TEXT NOT NULL,
            revision INTEGER NOT NULL CHECK(typeof(revision)='integer' AND revision>0),
            room_sequence INTEGER NOT NULL CHECK(typeof(room_sequence)='integer' AND room_sequence>0),
            updated_at_ms INTEGER NOT NULL CHECK(typeof(updated_at_ms)='integer' AND updated_at_ms>=0),
            source_event_id TEXT NOT NULL,
            canonical_digest BLOB NOT NULL CHECK(length(canonical_digest)=32),
            PRIMARY KEY(room_id,user_id)
        );
        CREATE INDEX group_nickname_room_sequence ON group_nickname_invalidations(room_id,room_sequence);
        CREATE INDEX group_nickname_invalid_sequence ON group_nickname_invalidations(room_id)
            WHERE typeof(room_sequence)<>'integer' OR room_sequence<1;
        CREATE TABLE group_nickname_effects (
            source_event_id TEXT NOT NULL, room_id TEXT NOT NULL, user_id TEXT NOT NULL,
            revision INTEGER NOT NULL CHECK(typeof(revision)='integer' AND revision>0),
            room_sequence INTEGER NOT NULL CHECK(typeof(room_sequence)='integer' AND room_sequence>0),
            updated_at_ms INTEGER NOT NULL CHECK(typeof(updated_at_ms)='integer' AND updated_at_ms>=0),
            canonical_digest BLOB NOT NULL CHECK(length(canonical_digest)=32),
            PRIMARY KEY(source_event_id,room_id), UNIQUE(room_id,user_id,revision), UNIQUE(room_id,room_sequence)
        );
        """
}
