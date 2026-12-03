import Foundation
import IMV2Core
import IMV2ServerContracts
import NIOCore
import PostgresNIO

package enum V2RoomCDCError: Error {
    case malformedReplicationFrame
    case unexpectedPublicationRelation
    case transactionLimitExceeded
}

package struct V2RoomCDCCommit: Sendable {
    package let endLSN: UInt64
    package let facts: [V2RoomDispatchFact]
}

package enum V2RoomCDCFrame: Sendable {
    case keepalive(replyRequested: Bool)
    case changes([V2RoomCDCCommit])
}

/// Decodes pgoutput protocol v1 with binary tuples and streaming disabled.
/// Incomplete transactions never leave the decoder and are discarded on reconnect.
package struct V2PgOutputRoomDispatchDecoder {
    private static let maxTransactionFacts = 4_096
    private var relations: [UInt32: Relation] = [:]
    private var transaction: Transaction?
    private var lastCommitEnd: UInt64 = 0

    package init() {}

    package mutating func decodeCopyData(_ frame: ByteBuffer) throws -> V2RoomCDCFrame {
        var frame = frame
        switch try frame.cdcReadInteger(as: UInt8.self) {
        case 107: // k: primary keepalive
            _ = try frame.cdcReadInteger(as: UInt64.self)
            _ = try frame.cdcReadInteger(as: Int64.self)
            let flags = try frame.cdcReadInteger(as: UInt8.self)
            guard flags <= 1, frame.readableBytes == 0 else { throw V2RoomCDCError.malformedReplicationFrame }
            return .keepalive(replyRequested: flags == 1)
        case 119: // w: WAL data
            _ = try frame.cdcReadInteger(as: UInt64.self)
            _ = try frame.cdcReadInteger(as: UInt64.self)
            _ = try frame.cdcReadInteger(as: Int64.self)
            guard frame.readableBytes > 0 else { throw V2RoomCDCError.malformedReplicationFrame }
            var commits: [V2RoomCDCCommit] = []
            while frame.readableBytes > 0 {
                if let commit = try decodeMessage(&frame) { commits.append(commit) }
            }
            return .changes(commits)
        default:
            throw V2RoomCDCError.malformedReplicationFrame
        }
    }

    private mutating func decodeMessage(_ buffer: inout ByteBuffer) throws -> V2RoomCDCCommit? {
        switch try buffer.cdcReadInteger(as: UInt8.self) {
        case 66: // B: begin
            let finalLSN = try buffer.cdcReadInteger(as: UInt64.self)
            _ = try buffer.cdcReadInteger(as: Int64.self)
            _ = try buffer.cdcReadInteger(as: UInt32.self)
            guard transaction == nil, finalLSN >= lastCommitEnd else {
                throw V2RoomCDCError.malformedReplicationFrame
            }
            transaction = Transaction(finalLSN: finalLSN)
        case 67: // C: commit
            let flags = try buffer.cdcReadInteger(as: UInt8.self)
            let commitLSN = try buffer.cdcReadInteger(as: UInt64.self)
            let endLSN = try buffer.cdcReadInteger(as: UInt64.self)
            _ = try buffer.cdcReadInteger(as: Int64.self)
            guard let transaction, flags == 0, transaction.finalLSN == commitLSN,
                  endLSN > commitLSN, endLSN > lastCommitEnd else {
                throw V2RoomCDCError.malformedReplicationFrame
            }
            self.transaction = nil
            lastCommitEnd = endLSN
            return V2RoomCDCCommit(endLSN: endLSN, facts: transaction.facts)
        case 82: // R: relation
            let id = try buffer.cdcReadInteger(as: UInt32.self)
            let relation = try Relation.decode(&buffer)
            // A relation may be reassigned a new OID after a deploy or restore.
            relations = relations.filter { $0.value.source != relation.source }
            relations[id] = relation
        case 73: // I: insert
            let relationID = try buffer.cdcReadInteger(as: UInt32.self)
            guard let relation = relations[relationID], let count = transaction?.facts.count else {
                throw V2RoomCDCError.malformedReplicationFrame
            }
            guard count < Self.maxTransactionFacts else { throw V2RoomCDCError.transactionLimitExceeded }
            transaction?.facts.append(try relation.decodeInsert(&buffer))
        case 79: // O: upstream replication origin, when present
            guard transaction != nil else { throw V2RoomCDCError.malformedReplicationFrame }
            _ = try buffer.cdcReadInteger(as: UInt64.self)
            guard buffer.readNullTerminatedString() != nil else { throw V2RoomCDCError.malformedReplicationFrame }
        case 77: // M: logical message, including the idle-stream heartbeat
            let flags = try buffer.cdcReadInteger(as: UInt8.self)
            _ = try buffer.cdcReadInteger(as: UInt64.self)
            guard flags <= 1, flags == 0 || transaction != nil,
                  buffer.readNullTerminatedString() != nil else {
                throw V2RoomCDCError.malformedReplicationFrame
            }
            let length = Int(try buffer.cdcReadInteger(as: UInt32.self))
            guard length <= buffer.readableBytes else { throw V2RoomCDCError.malformedReplicationFrame }
            buffer.moveReaderIndex(forwardBy: length)
        default:
            throw V2RoomCDCError.malformedReplicationFrame
        }
        return nil
    }

    private struct Transaction {
        let finalLSN: UInt64
        var facts: [V2RoomDispatchFact] = []
    }
}

private struct Relation {
    enum Source: String {
        case completion = "message_send_completions"
        case roomEvent = "room_events"

        var columns: [String: Column] {
            switch self {
            case .completion:
                ["event_id": .eventID, "room_id": .roomID, "room_sequence": .sequence, "created_at": .createdAt,
                 "message_id": .messageID, "sender_user_id": .senderID, "direct_recipient_user_id": .recipientID,
                 "group_capacity_class": .groupCapacity, "accepted_membership_revision": .membership,
                 "dispatch_mentioned_user_ids": .mentions, "dispatch_mentions_everyone": .mentionsEveryone]
            case .roomEvent:
                ["event_id": .eventID, "room_id": .roomID, "room_sequence": .sequence, "created_at": .createdAt,
                 "actor_user_id": .senderID, "committed_membership_revision": .membership]
            }
        }
    }

    enum Column {
        case eventID, roomID, sequence, createdAt, messageID, senderID, recipientID, groupCapacity
        case membership, mentions, mentionsEveryone

        var type: PostgresDataType {
            switch self {
            case .eventID, .roomID, .messageID, .senderID, .recipientID: .uuid
            case .sequence, .membership: .int8
            case .createdAt: .timestamptz
            case .groupCapacity: .text
            case .mentions: .uuidArray
            case .mentionsEveryone: .bool
            }
        }
    }

    let source: Source
    // pgoutput relation metadata supplies the order once, before any tuples.
    let columns: [Column]

    static func decode(_ buffer: inout ByteBuffer) throws -> Self {
        guard buffer.readNullTerminatedString() == "im_v2",
              let table = buffer.readNullTerminatedString(), let source = Source(rawValue: table) else {
            throw V2RoomCDCError.unexpectedPublicationRelation
        }
        _ = try buffer.cdcReadInteger(as: UInt8.self) // replica identity
        var expected = source.columns
        let count = Int(try buffer.cdcReadInteger(as: UInt16.self))
        guard count == expected.count else { throw V2RoomCDCError.unexpectedPublicationRelation }
        var columns: [Column] = []
        columns.reserveCapacity(count)
        for _ in 0..<count {
            _ = try buffer.cdcReadInteger(as: UInt8.self) // replica key flags
            guard let name = buffer.readNullTerminatedString(), let column = expected.removeValue(forKey: name),
                  column.type.rawValue == (try buffer.cdcReadInteger(as: UInt32.self)) else {
                throw V2RoomCDCError.unexpectedPublicationRelation
            }
            _ = try buffer.cdcReadInteger(as: Int32.self) // type modifier
            columns.append(column)
        }
        return Relation(source: source, columns: columns)
    }

    func decodeInsert(_ buffer: inout ByteBuffer) throws -> V2RoomDispatchFact {
        guard try buffer.cdcReadInteger(as: UInt8.self) == 78, // N: new tuple
              Int(try buffer.cdcReadInteger(as: UInt16.self)) == columns.count else {
            throw V2RoomCDCError.malformedReplicationFrame
        }
        var eventID: UUID?, roomID: UUID?, senderID: UUID?, messageID: UUID?, recipientID: UUID?
        var sequence: Int64?, membership: Int64?, microseconds: Int64?
        var mentions: Set<UserID> = []
        var everyone = false
        var groupCapacity: V2GroupCapacityClass?
        for column in columns {
            let value = try Self.readField(&buffer)
            switch column {
            case .eventID: eventID = try value.cdcUUID()
            case .roomID: roomID = try value.cdcUUID()
            case .messageID: messageID = try value.cdcUUID()
            case .senderID: senderID = try value.cdcUUID()
            case .recipientID: recipientID = try value.cdcUUID()
            case .sequence: sequence = value.cdcInt64()
            case .membership: membership = value.cdcInt64()
            case .createdAt: microseconds = value.cdcInt64()
            case .mentions:
                guard let value else { throw V2RoomCDCError.malformedReplicationFrame }
                mentions = try Self.decodeMentions(value)
            case .mentionsEveryone:
                guard let value, value.readableBytes == 1,
                      let boolean = value.getInteger(at: value.readerIndex, as: UInt8.self), boolean <= 1 else {
                    throw V2RoomCDCError.malformedReplicationFrame
                }
                everyone = boolean == 1
            case .groupCapacity:
                if let value {
                    guard let name = value.getString(at: value.readerIndex, length: value.readableBytes),
                          let capacity = V2GroupCapacityClass(rawValue: name) else {
                        throw V2RoomCDCError.malformedReplicationFrame
                    }
                    groupCapacity = capacity
                }
            }
        }
        guard let eventID, let roomID, let sequence, sequence > 0, let membership, membership >= 0,
              let microseconds, groupCapacity == nil || recipientID == nil else {
            throw V2RoomCDCError.malformedReplicationFrame
        }
        if source == .completion, senderID == nil || messageID == nil {
            throw V2RoomCDCError.malformedReplicationFrame
        }
        return V2RoomDispatchFact(eventID: eventID, messageID: messageID, roomID: .init(uuid: roomID),
                                  roomSequence: UInt64(sequence), membershipRevision: UInt64(membership),
                                  senderID: senderID.map(UserID.init(uuid:)),
                                  directRecipientID: recipientID.map(UserID.init(uuid:)),
                                  groupCapacityClass: groupCapacity,
                                  mentionedUserIDs: mentions, mentionsEveryone: everyone,
                                  createdAtTimestamp: try V2PersistenceTimestamp(microseconds: microseconds))
    }

    private static func readField(_ buffer: inout ByteBuffer) throws -> ByteBuffer? {
        switch try buffer.cdcReadInteger(as: UInt8.self) {
        case 110: return nil // n: null
        case 98: // b: binary
            let length = Int(try buffer.cdcReadInteger(as: UInt32.self))
            let maxTupleField = 20 + 20 * V2MessageCommandLimits.maxMentions
            guard length <= maxTupleField, let value = buffer.readSlice(length: length) else {
                throw V2RoomCDCError.malformedReplicationFrame
            }
            return value
        default: throw V2RoomCDCError.malformedReplicationFrame
        }
    }

    private static func decodeMentions(_ value: ByteBuffer) throws -> Set<UserID> {
        var value = value
        let dimensions = try value.cdcReadInteger(as: UInt32.self)
        let hasNullBitmap = try value.cdcReadInteger(as: UInt32.self)
        let type = try value.cdcReadInteger(as: UInt32.self)
        // PostgreSQL may keep the bitmap after the last NULL was replaced.
        // The per-element length below rejects an actual NULL (-1).
        guard dimensions <= 1, hasNullBitmap <= 1, type == PostgresDataType.uuid.rawValue else {
            throw V2RoomCDCError.malformedReplicationFrame
        }
        if dimensions == 0, value.readableBytes == 0 { return [] }
        let count = Int(try value.cdcReadInteger(as: UInt32.self))
        let lowerBound = try value.cdcReadInteger(as: Int32.self)
        guard (1...V2MessageCommandLimits.maxMentions).contains(count), lowerBound == 1,
              value.readableBytes == 20 * count else { throw V2RoomCDCError.malformedReplicationFrame }
        var ids = Set<UserID>()
        for _ in 0..<count {
            guard try value.cdcReadInteger(as: UInt32.self) == 16,
                  let uuid = try value.readSlice(length: 16).cdcUUID() else {
                throw V2RoomCDCError.malformedReplicationFrame
            }
            ids.insert(.init(uuid: uuid))
        }
        return ids
    }
}

private extension ByteBuffer {
    mutating func cdcReadInteger<T: FixedWidthInteger>(as type: T.Type) throws -> T {
        guard let value = readInteger(as: type) else { throw V2RoomCDCError.malformedReplicationFrame }
        return value
    }
}

private extension Optional where Wrapped == ByteBuffer {
    func cdcUUID() throws -> UUID? {
        guard let bytes = self else { return nil }
        guard bytes.readableBytes == 16 else { throw V2RoomCDCError.malformedReplicationFrame }
        return try PostgresCell(bytes: bytes, dataType: .uuid, format: .binary, columnName: "uuid", columnIndex: 0)
            .decode(UUID.self)
    }

    func cdcInt64() -> Int64? {
        guard let bytes = self, bytes.readableBytes == 8 else { return nil }
        return bytes.getInteger(at: bytes.readerIndex)
    }
}
