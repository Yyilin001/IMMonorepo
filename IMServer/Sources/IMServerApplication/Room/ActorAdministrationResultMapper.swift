import Foundation
import IMActorContracts
import IMCore

extension ActorMembershipChangeResultWire {
    public init(_ value: RoomMembershipChange) {
        self.init(roomID: value.roomID, targetUserID: value.targetUserID,
                  action: value.action, membershipRevision: value.membershipRevision,
                  roomSequence: value.roomSequence, eventID: value.eventID,
                  createdAt: value.createdAt)
    }
    public func domain() throws -> RoomMembershipChange {
        try actorValidateDate(createdAt)
        return try .init(roomID: roomID, targetUserID: targetUserID, action: action,
                         membershipRevision: membershipRevision, roomSequence: roomSequence,
                         eventID: eventID, createdAt: createdAt)
    }
}

extension ActorMembershipOutcomeWire {
    public init(_ outcome: RoomMembershipChangeOutcome) {
        switch outcome {
        case .changed(let value): self = .changed(.init(value))
        case .idempotent(let value): self = .idempotent(.init(value))
        case .idempotencyConflict: self = .idempotencyConflict
        case .revisionConflict(let current): self = .revisionConflict(current: current)
        case .targetAlreadyMember: self = .targetAlreadyMember
        case .targetNotMember: self = .targetNotMember
        case .memberLimitReached: self = .memberLimitReached
        case .rateLimited(let seconds): self = .rateLimited(retryAfterSeconds: seconds)
        case .unavailable(let reason): self = .unavailable(.init(reason))
        }
    }
    public func domain() throws -> RoomMembershipChangeOutcome {
        switch self {
        case .changed(let value): return .changed(try value.domain())
        case .idempotent(let value): return .idempotent(try value.domain())
        case .idempotencyConflict: return .idempotencyConflict
        case .revisionConflict(let current):
            guard current <= UInt64(Int64.max) else { throw RevisionValidationError.outOfRange }
            return .revisionConflict(current: current)
        case .targetAlreadyMember: return .targetAlreadyMember
        case .targetNotMember: return .targetNotMember
        case .memberLimitReached: return .memberLimitReached
        case .rateLimited(let seconds):
            guard seconds >= 0 else { throw ActorAdministrationWireError.invalidRetryAfter }
            return .rateLimited(retryAfterSeconds: seconds)
        case .unavailable(let reason): return .unavailable(reason.toDomain())
        }
    }
}

extension ActorPinnedMessageResultWire {
    public init(_ value: PinnedMessage) {
        self.init(roomID: value.roomID, messageID: value.messageID,
                  isPinned: value.isPinned, roomSequence: value.roomSequence,
                  updatedAt: value.updatedAt)
    }
    public func domain() throws -> PinnedMessage {
        try actorValidateDate(updatedAt)
        return try .init(roomID: roomID, messageID: messageID, isPinned: isPinned,
                         roomSequence: roomSequence, updatedAt: updatedAt)
    }
}

extension ActorGroupAnnouncementResultWire {
    public init(_ value: GroupAnnouncement) {
        self.init(roomID: value.roomID, body: value.body, revision: value.revision,
                  roomSequence: value.roomSequence, updatedAt: value.updatedAt)
    }
    public func domain() throws -> GroupAnnouncement {
        try actorValidateDate(updatedAt)
        return try .init(roomID: roomID, body: body, revision: revision,
                         roomSequence: roomSequence, updatedAt: updatedAt)
    }
}

extension ActorRolePermissionsResultWire {
    public init(_ value: GroupRolePermissionsChange) {
        self.init(roomID: value.roomID, role: value.role,
                  permissions: actorSortedPermissions(value.permissions),
                  revision: value.revision, roomSequence: value.roomSequence)
    }
    public func domain() throws -> GroupRolePermissionsChange {
        let set = Set(permissions)
        guard set.count == permissions.count, permissions.count <= GroupPermission.allCases.count else {
            throw ActorAdministrationWireError.invalidPermissionList
        }
        return try .init(roomID: roomID, role: role, permissions: set,
                         revision: revision, roomSequence: roomSequence)
    }
}

extension ActorMemberRoleResultWire {
    public init(_ value: GroupMemberRoleChange) {
        self.init(roomID: value.roomID, targetUserID: value.targetUserID, role: value.role,
                  membershipRevision: value.membershipRevision, roomSequence: value.roomSequence)
    }
    public func domain() throws -> GroupMemberRoleChange {
        try .init(roomID: roomID, targetUserID: targetUserID, role: role,
                  membershipRevision: membershipRevision, roomSequence: roomSequence)
    }
}

private func actorCapabilityWire<Domain: Equatable & Sendable,
                                   Wire: Codable & Equatable & Sendable>(
    _ outcome: GroupCapabilitiesOutcome<Domain>,
    transform: (Domain) -> Wire
) -> ActorGroupCapabilityOutcomeWire<Wire> {
    switch outcome {
    case .applied(let value): .applied(transform(value))
    case .idempotent(let value): .idempotent(transform(value))
    case .idempotencyConflict: .idempotencyConflict
    case .alreadyInDesiredState: .alreadyInDesiredState
    case .revisionConflict: .revisionConflict
    case .rateLimited(let seconds): .rateLimited(retryAfterSeconds: seconds)
    case .unavailable(let reason): .unavailable(.init(reason))
    }
}

private func actorCapabilityDomain<Wire: Codable & Equatable & Sendable,
                                     Domain: Equatable & Sendable>(
    _ outcome: ActorGroupCapabilityOutcomeWire<Wire>,
    transform: (Wire) throws -> Domain
) throws -> GroupCapabilitiesOutcome<Domain> {
    switch outcome {
    case .applied(let value): return .applied(try transform(value))
    case .idempotent(let value): return .idempotent(try transform(value))
    case .idempotencyConflict: return .idempotencyConflict
    case .alreadyInDesiredState: return .alreadyInDesiredState
    case .revisionConflict: return .revisionConflict
    case .rateLimited(let seconds):
        guard seconds >= 0 else { throw ActorAdministrationWireError.invalidRetryAfter }
        return .rateLimited(retryAfterSeconds: seconds)
    case .unavailable(let reason): return .unavailable(reason.toDomain())
    }
}

extension ActorGroupCapabilityOutcomeWire where Value == ActorPinnedMessageResultWire {
    public init(_ outcome: GroupCapabilitiesOutcome<PinnedMessage>) {
        self = actorCapabilityWire(outcome, transform: ActorPinnedMessageResultWire.init)
    }
    public func domain() throws -> GroupCapabilitiesOutcome<PinnedMessage> {
        try actorCapabilityDomain(self) { try $0.domain() }
    }
}

extension ActorGroupCapabilityOutcomeWire where Value == GroupAvatarChange {
    public init(_ outcome: GroupCapabilitiesOutcome<GroupAvatarChange>) {
        self = actorCapabilityWire(outcome, transform: { $0 })
    }
    public func domain() throws -> GroupCapabilitiesOutcome<GroupAvatarChange> {
        try actorCapabilityDomain(self) { $0 }
    }
}

extension ActorGroupCapabilityOutcomeWire where Value == ActorGroupAnnouncementResultWire {
    public init(_ outcome: GroupCapabilitiesOutcome<GroupAnnouncement>) {
        self = actorCapabilityWire(outcome, transform: ActorGroupAnnouncementResultWire.init)
    }
    public func domain() throws -> GroupCapabilitiesOutcome<GroupAnnouncement> {
        try actorCapabilityDomain(self) { try $0.domain() }
    }
}

extension ActorGroupCapabilityOutcomeWire where Value == ActorRolePermissionsResultWire {
    public init(_ outcome: GroupCapabilitiesOutcome<GroupRolePermissionsChange>) {
        self = actorCapabilityWire(outcome, transform: ActorRolePermissionsResultWire.init)
    }
    public func domain() throws -> GroupCapabilitiesOutcome<GroupRolePermissionsChange> {
        try actorCapabilityDomain(self) { try $0.domain() }
    }
}

extension ActorGroupCapabilityOutcomeWire where Value == ActorMemberRoleResultWire {
    public init(_ outcome: GroupCapabilitiesOutcome<GroupMemberRoleChange>) {
        self = actorCapabilityWire(outcome, transform: ActorMemberRoleResultWire.init)
    }
    public func domain() throws -> GroupCapabilitiesOutcome<GroupMemberRoleChange> {
        try actorCapabilityDomain(self) { try $0.domain() }
    }
}

extension ActorModerationResultWire {
    public init(_ value: ModerationResult) {
        self.init(roomID: value.roomID, operationID: value.operationID, action: value.action,
                  targetUserID: value.targetUserID, messageID: value.messageID,
                  messageRevision: value.messageRevision, membershipRevision: value.membershipRevision,
                  muteUntil: value.muteUntil, roomSequence: value.roomSequence,
                  eventID: value.eventID, createdAt: value.createdAt)
    }
    public func domain() throws -> ModerationResult {
        try actorValidateDate(createdAt)
        if let muteUntil { try actorValidateDate(muteUntil) }
        return try .init(roomID: roomID, operationID: operationID, action: action,
                         targetUserID: targetUserID, messageID: messageID,
                         messageRevision: messageRevision, membershipRevision: membershipRevision,
                         muteUntil: muteUntil, roomSequence: roomSequence,
                         eventID: eventID, createdAt: createdAt)
    }
}

extension ActorModerationOutcomeWire {
    public init(_ outcome: ModerationOutcome) {
        switch outcome {
        case .applied(let value): self = .applied(.init(value))
        case .idempotent(let value): self = .idempotent(.init(value))
        case .idempotencyConflict: self = .idempotencyConflict
        case .targetNotMember: self = .targetNotMember
        case .messageAlreadyRedacted: self = .messageAlreadyRedacted
        case .actionAlreadyInDesiredState: self = .actionAlreadyInDesiredState
        case .rateLimited(let seconds): self = .rateLimited(retryAfterSeconds: seconds)
        case .unavailable(let reason): self = .unavailable(.init(reason))
        }
    }
    public func domain() throws -> ModerationOutcome {
        switch self {
        case .applied(let value): return .applied(try value.domain())
        case .idempotent(let value): return .idempotent(try value.domain())
        case .idempotencyConflict: return .idempotencyConflict
        case .targetNotMember: return .targetNotMember
        case .messageAlreadyRedacted: return .messageAlreadyRedacted
        case .actionAlreadyInDesiredState: return .actionAlreadyInDesiredState
        case .rateLimited(let seconds):
            guard seconds >= 0 else { throw ActorAdministrationWireError.invalidRetryAfter }
            return .rateLimited(retryAfterSeconds: seconds)
        case .unavailable(let reason): return .unavailable(reason.toDomain())
        }
    }
}

extension ActorGroupMemberPresentationWire {
    public init(_ value: GroupMemberPresentation) {
        self.init(roomID: value.roomID, userID: value.userID,
                  groupNickname: value.groupNickname, revision: value.revision)
    }
    public func domain() throws -> GroupMemberPresentation {
        let value = try GroupMemberPresentation(roomID: roomID, userID: userID,
                                                   groupNickname: groupNickname, revision: revision)
        guard value.groupNickname == groupNickname else {
            throw ProfilePresentationValidationError.invalidDisplayName
        }
        return value
    }
}

extension ActorGroupNicknamePageWire {
    public init(_ value: GroupNicknamePage) {
        self.init(values: value.values.map(ActorGroupMemberPresentationWire.init),
                  nextCursor: value.nextCursor)
    }
    public func domain() throws -> GroupNicknamePage {
        guard values.count <= 500 else { throw ActorAdministrationWireError.invalidPageLimit }
        return .init(values: try values.map { try $0.domain() }, nextCursor: nextCursor)
    }
}
