import Foundation

public enum ProfileDisplayNamePatch: Equatable, Codable, Sendable {
    case unchanged
    case set(String)
}
public enum ProfileAvatarPatch: Equatable, Codable, Sendable {
    case unchanged
    case remove
    case set(AvatarReference)
}
public enum ProfileOperationValidationError: Error, Equatable, Sendable {
    case emptyPatch, invalidDeadline, invalidReceipt
}

public struct ProfilePatch: Equatable, Codable, Sendable {
    public let displayName: ProfileDisplayNamePatch
    public let avatar: ProfileAvatarPatch
    public init(displayName: ProfileDisplayNamePatch = .unchanged, avatar: ProfileAvatarPatch = .unchanged) throws {
        guard displayName != .unchanged || avatar != .unchanged else { throw ProfileOperationValidationError.emptyPatch }
        self.displayName = displayName; self.avatar = avatar
    }
    private enum CodingKeys: String, CodingKey { case displayName, avatar }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(displayName: values.decode(ProfileDisplayNamePatch.self, forKey: .displayName), avatar: values.decode(ProfileAvatarPatch.self, forKey: .avatar))
    }
}

public struct ProfileUpdateCommand: Equatable, Sendable {
    public let actorUserID: UserID
    public let operationID: ProfileUpdateOperationID
    public let expectedRevision: ProfileRevision
    public let patch: ProfilePatch
    public let firstSubmissionDeadlineMilliseconds: UInt64
    public let fingerprint: OperationFingerprint
    public init(actorUserID: UserID, operationID: ProfileUpdateOperationID, expectedRevision: ProfileRevision,
                patch: ProfilePatch, firstSubmissionDeadlineMilliseconds: UInt64) throws {
        guard firstSubmissionDeadlineMilliseconds > 0, firstSubmissionDeadlineMilliseconds <= UInt64(Int64.max) else {
            throw ProfileOperationValidationError.invalidDeadline
        }
        let name: ProfileDisplayNamePatch
        switch patch.displayName {
        case .unchanged: name = .unchanged
        case .set(let input):
            let identity = try PublicIdentity(userID: actorUserID, handle: .init("profile_update"), displayName: input, accountKind: .regular)
            name = .set(identity.displayName)
        }
        self.actorUserID = actorUserID; self.operationID = operationID; self.expectedRevision = expectedRevision
        self.patch = try .init(displayName: name, avatar: patch.avatar)
        self.firstSubmissionDeadlineMilliseconds = firstSubmissionDeadlineMilliseconds
        var fields: [OperationFingerprintField] = [
            .init("actor", .text(actorUserID.rawValue)), .init("operation", .text(operationID.rawValue)),
            .init("expectedRevision", .unsigned(expectedRevision.rawValue)),
            .init("firstSubmissionDeadline", .unsigned(firstSubmissionDeadlineMilliseconds))
        ]
        switch name {
        case .unchanged: fields.append(.init("displayName", .absent))
        case .set(let value): fields.append(.init("displayName", .text(value)))
        }
        switch patch.avatar {
        case .unchanged: fields.append(.init("avatarAction", .text("unchanged")))
        case .remove: fields.append(.init("avatarAction", .text("remove")))
        case .set(let avatar): fields.append(.init("avatarAction", .text("set"))); fields.append(.init("avatar", .text(avatar.mediaID.rawValue)))
        }
        self.fingerprint = try .init(kind: .profileUpdate, fields: fields)
    }
}

public enum ProfileOperationRejection: Equatable, Codable, Sendable {
    case revisionConflict(current: ProfileRevision)
    case avatarUnavailable
    case expiredUnsubmitted
}
public enum ProfileOperationTerminalOutcome: Equatable, Codable, Sendable {
    case committed(revision: ProfileRevision, visibilityRevision: ProfileRevision)
    case rejected(ProfileOperationRejection)
    case closed
}
public struct ProfileOperationReceipt: Equatable, Codable, Sendable {
    public let actorUserID: UserID
    public let operationID: ProfileUpdateOperationID
    public let fingerprint: OperationFingerprint
    public let outcome: ProfileOperationTerminalOutcome
    public let resolvedAtMilliseconds: UInt64
    public init(actorUserID: UserID, operationID: ProfileUpdateOperationID, fingerprint: OperationFingerprint,
                outcome: ProfileOperationTerminalOutcome, resolvedAtMilliseconds: UInt64) throws {
        guard resolvedAtMilliseconds <= UInt64(Int64.max) else { throw ProfileOperationValidationError.invalidReceipt }
        self.actorUserID = actorUserID; self.operationID = operationID; self.fingerprint = fingerprint
        self.outcome = outcome; self.resolvedAtMilliseconds = resolvedAtMilliseconds
    }
    public func validates(actorUserID: UserID, operationID: ProfileUpdateOperationID, fingerprint: OperationFingerprint) -> Bool {
        self.actorUserID == actorUserID && self.operationID == operationID && self.fingerprint == fingerprint
    }
    private enum CodingKeys: String, CodingKey { case actorUserID, operationID, fingerprint, outcome, resolvedAtMilliseconds }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(actorUserID: values.decode(UserID.self, forKey: .actorUserID), operationID: values.decode(ProfileUpdateOperationID.self, forKey: .operationID), fingerprint: values.decode(OperationFingerprint.self, forKey: .fingerprint), outcome: values.decode(ProfileOperationTerminalOutcome.self, forKey: .outcome), resolvedAtMilliseconds: values.decode(UInt64.self, forKey: .resolvedAtMilliseconds))
    }
}
public struct ProfileUpdateResult: Equatable, Codable, Sendable {
    public let receipt: ProfileOperationReceipt
    public let currentSnapshot: ProfileView?
    public init(receipt: ProfileOperationReceipt, currentSnapshot: ProfileView?) {
        self.receipt = receipt; self.currentSnapshot = currentSnapshot
    }
}
public struct ProfileOperationRecoveryRequest: Equatable, Codable, Sendable {
    public let actorUserID: UserID
    public let operationID: ProfileUpdateOperationID
    public let fingerprint: OperationFingerprint
    public let action: OperationRecoveryRequest.Action
    public init(actorUserID: UserID, operationID: ProfileUpdateOperationID, fingerprint: OperationFingerprint, action: OperationRecoveryRequest.Action) {
        self.actorUserID = actorUserID; self.operationID = operationID; self.fingerprint = fingerprint; self.action = action
    }
}
public enum ProfileOperationRecoveryResult: Equatable, Codable, Sendable {
    case receipt(ProfileOperationReceipt, currentSnapshot: ProfileView?)
    case unresolved
    case fingerprintConflict
}
