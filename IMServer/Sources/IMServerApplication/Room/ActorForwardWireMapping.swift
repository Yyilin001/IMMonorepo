import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

extension ActorForwardMessageResultWire {
    package init(domain: ForwardMessageResult) {
        self.init(sourceMessageID: domain.sourceMessageID, targetRoomID: domain.targetRoomID,
                  messageID: domain.messageID, roomSequence: domain.roomSequence,
                  errorCode: domain.errorCode)
    }

    func toDomain() throws -> ForwardMessageResult {
        try .init(sourceMessageID: sourceMessageID, targetRoomID: targetRoomID,
                  messageID: messageID, roomSequence: roomSequence, errorCode: errorCode)
    }
}

extension ActorForwardExportWire {
    package init(domain: ForwardExport) {
        self.init(payload: domain.payload, digest: domain.digest,
                  intent: .init(domain: domain.intent))
    }

    package func toDomain() throws -> ForwardExport {
        let validated = try ForwardExport(payload: payload, digest: digest)
        guard validated.intent == intent.toDomain() else {
            throw ForwardExportError.corruptPersistenceState
        }
        return validated
    }
}

extension ActorForwardExportIntentWire {
    init(domain: ForwardExportIntent) {
        self.init(version: domain.version, exportID: domain.exportID,
                  actorUserID: domain.actorUserID, operationID: domain.operationID,
                  sourceRoomID: domain.sourceRoomID, sourceMessageID: domain.sourceMessageID,
                  sourceRevision: domain.sourceRevision,
                  sourceSenderUserID: domain.sourceSenderUserID,
                  sourceShardID: domain.sourceShardID, sourceEpoch: domain.sourceEpoch,
                  targetRoomID: domain.targetRoomID,
                  targetClientMessageID: domain.targetClientMessageID,
                  targetShardID: domain.targetShardID, targetEpoch: domain.targetEpoch,
                  text: domain.text, entities: domain.entities,
                  media: domain.media.map(ActorForwardExportMediaWire.init(domain:)))
    }

    func toDomain() -> ForwardExportIntent {
        .init(version: version, exportID: exportID, actorUserID: actorUserID,
              operationID: operationID, sourceRoomID: sourceRoomID,
              sourceMessageID: sourceMessageID, sourceRevision: sourceRevision,
              sourceSenderUserID: sourceSenderUserID, sourceShardID: sourceShardID,
              sourceEpoch: sourceEpoch, targetRoomID: targetRoomID,
              targetClientMessageID: targetClientMessageID, targetShardID: targetShardID,
              targetEpoch: targetEpoch, text: text, entities: entities,
              media: media.map { $0.toDomain() })
    }
}

extension ActorForwardExportMediaWire {
    init(domain: ForwardExportMedia) {
        self.init(mediaID: domain.mediaID, uploadSessionID: domain.uploadSessionID,
                  contentType: domain.contentType, byteCount: domain.byteCount, displayName: domain.displayName)
    }

    func toDomain() -> ForwardExportMedia {
        .init(mediaID: mediaID, uploadSessionID: uploadSessionID,
              contentType: contentType, byteCount: byteCount, displayName: displayName)
    }
}

extension ActorForwardImportOutcomeWire {
    package init(domain: ForwardImportOutcome) {
        switch domain {
        case .accepted(let id, let sequence): self = .accepted(messageID: id, roomSequence: sequence)
        case .rejected(let code): self = .rejected(code: code)
        case .pending(let reason): self = .pending(.init(domain: reason))
        }
    }

    package func toDomain() throws -> ForwardImportOutcome {
        switch self {
        case .accepted(let id, let sequence):
            guard sequence > 0, sequence <= UInt64(Int64.max) else {
                throw ForwardInboxError.corruptPersistenceState
            }
            return .accepted(messageID: id, roomSequence: sequence)
        case .rejected(let code): return .rejected(code: code)
        case .pending(let reason): return .pending(reason.toDomain())
        }
    }
}

extension ActorForwardImportPendingReasonWire {
    init(domain: ForwardImportPendingReason) {
        switch domain {
        case .media: self = .media
        case .admission: self = .admission
        case .finalization: self = .finalization
        }
    }

    func toDomain() -> ForwardImportPendingReason {
        switch self {
        case .media: .media
        case .admission: .admission
        case .finalization: .finalization
        }
    }
}
