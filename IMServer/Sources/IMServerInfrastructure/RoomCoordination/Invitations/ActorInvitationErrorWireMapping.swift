import IMServerApplication
import IMActorContracts
import IMCore

extension ActorInvitationErrorWire {
    public init(domain: GroupInvitationServiceError) {
        switch domain {
        case .invalidConfiguration: self = .invalidConfiguration
        case .invalidRequest: self = .invalidRequest
        case .roomNotFound: self = .roomNotFound
        case .inviteNotFound: self = .inviteNotFound
        case .requestNotFound: self = .requestNotFound
        case .permissionDenied: self = .permissionDenied
        case .rateLimited: self = .rateLimited
        case .conflict: self = .conflict
        case .creationExpired: self = .creationExpired
        case .ownerChanged: self = .ownerChanged
        case .corruptPersistenceState: self = .corruptPersistenceState
        }
    }
    public func toServiceError() throws -> GroupInvitationServiceError {
        switch self {
        case .invalidConfiguration: .invalidConfiguration
        case .invalidRequest: .invalidRequest
        case .roomNotFound: .roomNotFound
        case .inviteNotFound: .inviteNotFound
        case .requestNotFound: .requestNotFound
        case .permissionDenied: .permissionDenied
        case .rateLimited: .rateLimited
        case .conflict: .conflict
        case .creationExpired: .creationExpired
        case .ownerChanged: .ownerChanged
        case .corruptPersistenceState: .corruptPersistenceState
        default: throw GroupInvitationServiceError.invalidRequest
        }
    }
    public init(directoryError: GroupInviteDirectoryError) {
        switch directoryError {
        case .invalidRequest: self = .invalidRequest
        case .conflict: self = .directoryConflict
        case .ownerResultMismatch: self = .ownerResultMismatch
        case .corruptPersistenceState: self = .corruptPersistenceState
        }
    }
    public func toDirectoryError() throws -> GroupInviteDirectoryError {
        switch self {
        case .invalidRequest: .invalidRequest
        case .directoryConflict: .conflict
        case .ownerResultMismatch: .ownerResultMismatch
        case .corruptPersistenceState: .corruptPersistenceState
        default: throw GroupInvitationServiceError.invalidRequest
        }
    }
    public init(validationError: GroupInvitationValidationError) {
        switch validationError {
        case .invalidSecret: self = .invalidSecret
        case .invalidLink: self = .invalidLink
        case .invalidPreview: self = .invalidPreview
        case .invalidRequest: self = .invalidGroupJoinRequest
        }
    }
    public func toValidationError() throws -> GroupInvitationValidationError {
        switch self {
        case .invalidSecret: .invalidSecret
        case .invalidLink: .invalidLink
        case .invalidPreview: .invalidPreview
        case .invalidGroupJoinRequest: .invalidRequest
        default: throw GroupInvitationServiceError.invalidRequest
        }
    }
}
