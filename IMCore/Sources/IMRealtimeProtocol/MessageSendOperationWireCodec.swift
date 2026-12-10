import Foundation
import IMCore

public enum MessageSendOperationWireCodecError: Error, Equatable, Sendable {
    case invalidField
    case fingerprintMismatch
}

/// Converts the complete send contract using 16-byte binary UUIDs and typed entity enums.
public enum MessageSendOperationWireCodec {
    public static let defaultMessageLimits = try! MessageCommandLimits(maxUTF8Bytes: 65_536)

    public static func encode(command value: MessageSendOperationCommand) throws -> IMMessageSendOperation {
        let command = value.command
        var wire = IMMessageSendOperation()
        wire.roomID = try requireUUIDBytes(command.roomID)
        wire.senderUserID = try requireUUIDBytes(command.senderUserID)
        wire.clientMessageID = try requireUUIDBytes(command.clientMessageID)
        wire.text = command.text
        wire.mediaIds = try command.media.map { try requireUUIDBytes($0.mediaID) }
        wire.mentions = try command.mentions.map { mention in
            var item = IMMessageSendMention()
            switch mention {
            case .user(let user): item.userID = try requireUUIDBytes(user)
            case .everyone: item.everyone = true
            }
            return item
        }
        wire.entities = command.entities.map { entity in
            var item = IMMessageSendEntity()
            item.offsetUtf16 = UInt32(entity.offsetUTF16)
            item.lengthUtf16 = UInt32(entity.lengthUTF16)
            item.kind = RealtimeWirePrimitivesCodec.encode(entityKind: entity.kind)
            if let url = entity.linkURL { item.linkURL = url.absoluteString }
            return item
        }
        if let reply = command.replyTo { wire.replyToMessageID = try requireUUIDBytes(reply.messageID) }
        wire.firstSubmissionDeadlineMs = value.firstSubmissionDeadlineMilliseconds
        wire.domainFingerprintVersion = UInt32(command.fingerprint.version)
        wire.domainFingerprint = command.fingerprint.digest
        let fingerprint = try value.fingerprint
        wire.fingerprintVersion = UInt32(fingerprint.version)
        wire.fingerprint = fingerprint.digest
        return wire
    }

    public static func decode(command wire: IMMessageSendOperation, limits: MessageCommandLimits = defaultMessageLimits) throws -> MessageSendOperationCommand {
        let media = try wire.mediaIds.map { MediaReference(mediaID: try decodeUUID($0)) }
        let mentions = try wire.mentions.map { item -> MentionTarget in
            switch item.target {
            case .userID(let user)?: return .user(try decodeUUID(user))
            case .everyone(true)?: return .everyone
            default: throw MessageSendOperationWireCodecError.invalidField
            }
        }
        let entities = try wire.entities.map { item -> MessageEntity in
            guard let offset = Int(exactly: item.offsetUtf16),
                  let length = Int(exactly: item.lengthUtf16),
                  let kind = RealtimeWirePrimitivesCodec.decode(entityKind: item.kind)
            else {
                throw MessageSendOperationWireCodecError.invalidField
            }
            let url = item.hasLinkURL ? URL(string: item.linkURL) : nil
            if item.hasLinkURL && url == nil { throw MessageSendOperationWireCodecError.invalidField }
            return try MessageEntity(offsetUTF16: offset, lengthUTF16: length, kind: kind, linkURL: url)
        }
        let reply = try wire.hasReplyToMessageID ? MessageReplyReference(messageID: decodeUUID(wire.replyToMessageID)) : nil
        let payload = try SendMessageCommand(
            roomID: decodeUUID(wire.roomID),
            senderUserID: decodeUUID(wire.senderUserID),
            clientMessageID: decodeUUID(wire.clientMessageID),
            text: wire.text,
            media: media,
            mentions: mentions,
            entities: entities,
            replyTo: reply,
            limits: limits
        )
        let value = try MessageSendOperationCommand(command: payload, firstSubmissionDeadlineMilliseconds: wire.firstSubmissionDeadlineMs)
        let fingerprint = try value.fingerprint
        guard wire.domainFingerprintVersion == UInt32(payload.fingerprint.version),
              wire.domainFingerprint == payload.fingerprint.digest,
              wire.fingerprintVersion == UInt32(fingerprint.version),
              wire.fingerprint == fingerprint.digest
        else {
            throw MessageSendOperationWireCodecError.fingerprintMismatch
        }
        return value
    }

    public static func encode(recovery value: MessageSendOperationRecoveryRequest) throws -> IMMessageSendOperationRecover {
        guard let deadline = value.firstSubmissionDeadlineMilliseconds, deadline > 0 else {
            throw MessageSendOperationWireCodecError.invalidField
        }
        guard value.hasMatchingDeadlineFingerprint else {
            throw MessageSendOperationWireCodecError.fingerprintMismatch
        }
        var wire = IMMessageSendOperationRecover()
        wire.identity = try encode(identity: value.identity)
        wire.fingerprint = encode(fingerprint: value.fingerprint)
        wire.domainFingerprint = encode(fingerprint: value.domainFingerprint)
        wire.action = value.action == .query ? .query : .closeIfAbsent
        wire.firstSubmissionDeadlineMs = deadline
        return wire
    }

    public static func decode(recovery wire: IMMessageSendOperationRecover) throws -> MessageSendOperationRecoveryRequest {
        guard wire.hasIdentity, wire.hasFingerprint, wire.hasDomainFingerprint, wire.firstSubmissionDeadlineMs > 0 else {
            throw MessageSendOperationWireCodecError.invalidField
        }
        let action: OperationRecoveryRequest.Action
        switch wire.action {
        case .query: action = .query
        case .closeIfAbsent: action = .closeIfAbsent
        default: throw MessageSendOperationWireCodecError.invalidField
        }
        let request = try MessageSendOperationRecoveryRequest(
            identity: decode(identity: wire.identity),
            fingerprint: decode(fingerprint: wire.fingerprint),
            domainFingerprint: SendMessageFingerprint(
                version: checkedUInt16(wire.domainFingerprint.version),
                digest: wire.domainFingerprint.digest
            ),
            action: action,
            firstSubmissionDeadlineMilliseconds: wire.firstSubmissionDeadlineMs
        )
        guard request.hasMatchingDeadlineFingerprint else {
            throw MessageSendOperationWireCodecError.fingerprintMismatch
        }
        return request
    }

    public static func encode(result value: MessageSendOperationRecoveryResult) throws -> IMMessageSendOperationResult {
        var wire = IMMessageSendOperationResult()
        switch value {
        case .unresolved:
            wire.unresolved = true
        case .fingerprintConflict:
            wire.fingerprintConflict = true
        case .deferred(let hint):
            var item = IMMessageSendOperationRetryHint()
            item.identity = try encode(identity: hint.identity)
            item.fingerprint = encode(fingerprint: hint.fingerprint)
            item.reason = hint.reason == .rateLimited ? .rateLimited : .admissionUnavailable
            if let delay = hint.retryAfterMilliseconds { item.retryAfterMs = delay }
            wire.deferred = item
        case .receipt(let receipt):
            var item = IMMessageSendOperationReceipt()
            item.identity = try encode(identity: receipt.identity)
            item.fingerprint = encode(fingerprint: receipt.fingerprint)
            item.resolvedAtMs = receipt.resolvedAtMilliseconds
            switch receipt.outcome {
            case .accepted(let accepted):
                var outcome = IMMessageSendOperationAcceptance()
                outcome.messageID = try requireUUIDBytes(accepted.messageID)
                outcome.roomSequence = accepted.roomSequence
                item.accepted = outcome
            case .rejected(let rejection):
                var outcome = IMMessageSendOperationRejection()
                switch rejection {
                case .expiredUnsubmitted: outcome.reason = .expiredUnsubmitted
                case .permissionDenied: outcome.reason = .permissionDenied
                case .roomNotFound: outcome.reason = .roomNotFound
                case .invalidContent: outcome.reason = .invalidContent
                case .directPolicyDenied: outcome.reason = .directPolicyDenied
                case .closedUnsubmitted: outcome.reason = .closedUnsubmitted
                }
                item.rejected = outcome
            }
            wire.receipt = item
        }
        return wire
    }

    public static func decode(result wire: IMMessageSendOperationResult) throws -> MessageSendOperationRecoveryResult {
        switch wire.result {
        case .unresolved(true)?:
            return .unresolved
        case .fingerprintConflict(true)?:
            return .fingerprintConflict
        case .deferred(let item)?:
            guard item.hasIdentity, item.hasFingerprint else { throw MessageSendOperationWireCodecError.invalidField }
            let reason: MessageOperationRetryHint.Reason
            switch item.reason {
            case .rateLimited: reason = .rateLimited
            case .admissionUnavailable: reason = .admissionUnavailable
            default: throw MessageSendOperationWireCodecError.invalidField
            }
            return .deferred(try .init(
                identity: decode(identity: item.identity),
                fingerprint: decode(fingerprint: item.fingerprint),
                reason: reason,
                retryAfterMilliseconds: item.hasRetryAfterMs ? item.retryAfterMs : nil
            ))
        case .receipt(let item)?:
            guard item.hasIdentity, item.hasFingerprint else { throw MessageSendOperationWireCodecError.invalidField }
            let outcome: MessageSendOperationTerminalOutcome
            switch item.outcome {
            case .accepted(let accepted)?:
                outcome = .accepted(try .init(messageID: decodeUUID(accepted.messageID), roomSequence: accepted.roomSequence))
            case .rejected(let rejected)?:
                let reason: MessageSendOperationRejection
                switch rejected.reason {
                case .expiredUnsubmitted: reason = .expiredUnsubmitted
                case .permissionDenied: reason = .permissionDenied
                case .roomNotFound: reason = .roomNotFound
                case .invalidContent: reason = .invalidContent
                case .directPolicyDenied: reason = .directPolicyDenied
                case .closedUnsubmitted: reason = .closedUnsubmitted
                default: throw MessageSendOperationWireCodecError.invalidField
                }
                outcome = .rejected(reason)
            default:
                throw MessageSendOperationWireCodecError.invalidField
            }
            return .receipt(try .init(
                identity: decode(identity: item.identity),
                fingerprint: decode(fingerprint: item.fingerprint),
                outcome: outcome,
                resolvedAtMilliseconds: item.resolvedAtMs
            ))
        default:
            throw MessageSendOperationWireCodecError.invalidField
        }
    }

    private static func encode(identity: OperationIdentity) throws -> IMMessageSendOperationIdentity {
        var wire = IMMessageSendOperationIdentity()
        wire.accountID = try requireUUIDBytes(identity.accountID)
        guard case .room(let room) = identity.scope else {
            throw MessageSendOperationWireCodecError.invalidField
        }
        wire.roomID = try requireUUIDBytes(room)
        guard case .sendMessage(let clientMessageID) = identity.operation else {
            throw MessageSendOperationWireCodecError.invalidField
        }
        wire.operationID = try requireUUIDBytes(clientMessageID)
        return wire
    }

    private static func decode(identity wire: IMMessageSendOperationIdentity) throws -> OperationIdentity {
        try .init(
            accountID: decodeUUID(wire.accountID),
            scope: .room(decodeUUID(wire.roomID)),
            operation: .sendMessage(decodeUUID(wire.operationID))
        )
    }

    private static func encode(fingerprint: OperationFingerprint) -> IMMessageSendOperationFingerprint {
        var wire = IMMessageSendOperationFingerprint()
        wire.version = UInt32(fingerprint.version)
        wire.digest = fingerprint.digest
        return wire
    }

    private static func encode(fingerprint: SendMessageFingerprint) -> IMMessageSendOperationFingerprint {
        var wire = IMMessageSendOperationFingerprint()
        wire.version = UInt32(fingerprint.version)
        wire.digest = fingerprint.digest
        return wire
    }

    private static func decode(fingerprint wire: IMMessageSendOperationFingerprint) throws -> OperationFingerprint {
        try .init(version: checkedUInt16(wire.version), digest: wire.digest)
    }

    private static func requireUUIDBytes<T>(_ id: Identifier<T>) throws -> Data {
        guard let bytes = id.wireBytes else { throw MessageSendOperationWireCodecError.invalidField }
        return bytes
    }

    private static func decodeUUID<T>(_ bytes: Data) throws -> Identifier<T> {
        do {
            return try Identifier<T>(wireBytes: bytes)
        } catch {
            throw MessageSendOperationWireCodecError.invalidField
        }
    }

    private static func checkedUInt16(_ value: UInt32) throws -> UInt16 {
        guard let value = UInt16(exactly: value) else { throw MessageSendOperationWireCodecError.invalidField }
        return value
    }
}
