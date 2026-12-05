import IMServerContracts
import IMActorContracts

public extension ActorForwardFailureWire {
    init?(domainError: any Error) {
        switch domainError {
        case let error as ForwardExportError:
            switch error {
            case .ownerChanged, .corruptPersistenceState: return nil
            case .invalidRequest: self = .export(.invalidRequest)
            case .sourceUnavailable: self = .export(.sourceUnavailable)
            case .sourceChanged: self = .export(.sourceChanged)
            case .mediaUnavailable: self = .export(.mediaUnavailable)
            case .idempotencyConflict: self = .export(.idempotencyConflict)
            case .capacityExceeded: self = .export(.capacityExceeded)
            case .payloadCompacted: self = .export(.payloadCompacted)
            }
        case let error as ForwardInboxError:
            switch error {
            case .ownerChanged, .corruptPersistenceState: return nil
            case .targetNotFound: self = .inbox(.targetNotFound)
            case .idempotencyConflict: self = .inbox(.idempotencyConflict)
            case .capacityExceeded: self = .inbox(.capacityExceeded)
            }
        default: return nil
        }
    }

    func domainError() -> any Error {
        switch self {
        case .export(let value):
            switch value {
            case .invalidRequest: ForwardExportError.invalidRequest
            case .sourceUnavailable: ForwardExportError.sourceUnavailable
            case .sourceChanged: ForwardExportError.sourceChanged
            case .mediaUnavailable: ForwardExportError.mediaUnavailable
            case .idempotencyConflict: ForwardExportError.idempotencyConflict
            case .capacityExceeded: ForwardExportError.capacityExceeded
            case .payloadCompacted: ForwardExportError.payloadCompacted
            }
        case .inbox(let value):
            switch value {
            case .targetNotFound: ForwardInboxError.targetNotFound
            case .idempotencyConflict: ForwardInboxError.idempotencyConflict
            case .capacityExceeded: ForwardInboxError.capacityExceeded
            }
        }
    }
}
