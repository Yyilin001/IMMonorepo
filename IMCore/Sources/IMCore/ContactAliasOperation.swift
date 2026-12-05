import Foundation

public struct ContactAliasUpdateCommand: Equatable, Codable, Sendable {
  public let ownerUserID: UserID
  public let targetUserID: UserID
  public let operationID: ContactAliasOperationID
  public let expectedRevision: ProfileRevision?
  public let remarkName: String?
  public let firstSubmissionDeadlineMilliseconds: UInt64
  public let identity: OperationIdentity
  public let fingerprint: OperationFingerprint
  public init(
    ownerUserID: UserID, targetUserID: UserID, operationID: ContactAliasOperationID,
    expectedRevision: ProfileRevision?, remarkName: String?,
    firstSubmissionDeadlineMilliseconds: UInt64
  ) throws {
    guard firstSubmissionDeadlineMilliseconds > 0,
      firstSubmissionDeadlineMilliseconds <= UInt64(Int64.max)
    else {
      throw PresentationOperationValidationError.invalidDeadline
    }
    let validated = try ContactAlias(
      ownerUserID: ownerUserID, targetUserID: targetUserID, remarkName: remarkName,
      revision: .init(rawValue: 1)!)
    self.ownerUserID = ownerUserID
    self.targetUserID = targetUserID
    self.operationID = operationID
    self.expectedRevision = expectedRevision
    self.remarkName = validated.remarkName
    self.firstSubmissionDeadlineMilliseconds = firstSubmissionDeadlineMilliseconds
    self.identity = try .init(
      accountID: ownerUserID, scope: .userPair(ownerUserID, targetUserID),
      operation: .contactAlias(operationID))
    self.fingerprint = try .init(
      kind: .contactAlias,
      fields: [
        .init("actor", .text(ownerUserID.rawValue)), .init("target", .text(targetUserID.rawValue)),
        .init("operation", .text(operationID.rawValue)),
        .init("expectedRevision", expectedRevision.map { .unsigned($0.rawValue) } ?? .absent),
        .init("name", validated.remarkName.map { .text($0) } ?? .absent),
        .init("firstSubmissionDeadline", .unsigned(firstSubmissionDeadlineMilliseconds)),
      ])
  }
  private enum CodingKeys: String, CodingKey {
    case ownerUserID, targetUserID, operationID, expectedRevision, remarkName,
      firstSubmissionDeadlineMilliseconds
  }
  public init(from decoder: any Decoder) throws {
    let v = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      ownerUserID: v.decode(UserID.self, forKey: .ownerUserID),
      targetUserID: v.decode(UserID.self, forKey: .targetUserID),
      operationID: v.decode(ContactAliasOperationID.self, forKey: .operationID),
      expectedRevision: v.decodeIfPresent(ProfileRevision.self, forKey: .expectedRevision),
      remarkName: v.decodeIfPresent(String.self, forKey: .remarkName),
      firstSubmissionDeadlineMilliseconds: v.decode(
        UInt64.self, forKey: .firstSubmissionDeadlineMilliseconds))
  }
}
public enum ContactAliasOperationRejection: Equatable, Codable, Sendable {
  case revisionConflict(current: ProfileRevision?)
  case permissionDenied, notFound, expiredUnsubmitted
}
public enum ContactAliasOperationTerminalOutcome: Equatable, Codable, Sendable {
  case committed(ContactAlias)
  case rejected(ContactAliasOperationRejection)
  case closed
}
/// An immutable original outcome. Adapters must verify identity and fingerprint against the frozen command.
public struct ContactAliasUpdateReceipt: Equatable, Codable, Sendable {
  public let identity: OperationIdentity
  public let fingerprint: OperationFingerprint
  public let outcome: ContactAliasOperationTerminalOutcome
  public let resolvedAtMilliseconds: UInt64
  public init(
    identity: OperationIdentity, fingerprint: OperationFingerprint,
    outcome: ContactAliasOperationTerminalOutcome, resolvedAtMilliseconds: UInt64
  ) throws {
    try validateContactAliasIdentity(identity)
    guard resolvedAtMilliseconds <= UInt64(Int64.max) else {
      throw PresentationOperationValidationError.invalidReceipt
    }
    if case .committed(let value) = outcome {
      guard case .userPair(let owner, let target) = identity.scope, value.ownerUserID == owner,
        value.targetUserID == target,
        try ContactAlias(
          ownerUserID: owner, targetUserID: target, remarkName: value.remarkName,
          revision: value.revision)
          == value
      else { throw PresentationOperationValidationError.invalidReceipt }
    }
    self.identity = identity
    self.fingerprint = fingerprint
    self.outcome = outcome
    self.resolvedAtMilliseconds = resolvedAtMilliseconds
  }
  public func validates(_ command: ContactAliasUpdateCommand) -> Bool {
    identity == command.identity && fingerprint == command.fingerprint
  }
  private enum CodingKeys: String, CodingKey {
    case identity, fingerprint, outcome, resolvedAtMilliseconds
  }
  public init(from decoder: any Decoder) throws {
    let v = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      identity: v.decode(OperationIdentity.self, forKey: .identity),
      fingerprint: v.decode(OperationFingerprint.self, forKey: .fingerprint),
      outcome: v.decode(ContactAliasOperationTerminalOutcome.self, forKey: .outcome),
      resolvedAtMilliseconds: v.decode(UInt64.self, forKey: .resolvedAtMilliseconds))
  }
}
public struct ContactAliasRecoveryRequest: Equatable, Codable, Sendable {
  public let identity: OperationIdentity
  public let fingerprint: OperationFingerprint
  public let action: OperationRecoveryRequest.Action
  public init(
    identity: OperationIdentity, fingerprint: OperationFingerprint,
    action: OperationRecoveryRequest.Action
  ) throws {
    try validateContactAliasIdentity(identity)
    self.identity = identity
    self.fingerprint = fingerprint
    self.action = action
  }
  private enum CodingKeys: String, CodingKey { case identity, fingerprint, action }
  public init(from decoder: any Decoder) throws {
    let v = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      identity: v.decode(OperationIdentity.self, forKey: .identity),
      fingerprint: v.decode(OperationFingerprint.self, forKey: .fingerprint),
      action: v.decode(OperationRecoveryRequest.Action.self, forKey: .action))
  }
}
public enum ContactAliasRecoveryResult: Equatable, Codable, Sendable {
  case receipt(ContactAliasUpdateReceipt)
  case unresolved, fingerprintConflict
}
private func validateContactAliasIdentity(_ identity: OperationIdentity) throws {
  switch (identity.operation, identity.scope) {
  case (.contactAlias, .userPair(let owner, let target)):
    guard owner == identity.accountID, target != owner else {
      throw PresentationOperationValidationError.invalidIdentity
    }
  default: throw PresentationOperationValidationError.invalidIdentity
  }
}

public enum PresentationOperationValidationError: Error, Equatable, Sendable {
  case invalidDeadline, invalidIdentity, invalidReceipt
}

/// Only the caller's editable field baseline; it grants no public profile display lease.
public struct ContactAliasSnapshot: Equatable, Codable, Sendable {
  public let ownerUserID: UserID
  public let targetUserID: UserID
  public let value: ContactAlias?
  public init(ownerUserID: UserID, targetUserID: UserID, value: ContactAlias?) throws {
    guard ownerUserID != targetUserID else {
      throw PresentationOperationValidationError.invalidIdentity
    }
    if let value {
      guard value.ownerUserID == ownerUserID, value.targetUserID == targetUserID,
        try ContactAlias(
          ownerUserID: ownerUserID, targetUserID: targetUserID, remarkName: value.remarkName,
          revision: value.revision) == value
      else {
        throw PresentationOperationValidationError.invalidReceipt
      }
    }
    self.ownerUserID = ownerUserID
    self.targetUserID = targetUserID
    self.value = value
  }
  private enum CodingKeys: String, CodingKey { case ownerUserID, targetUserID, value }
  public init(from decoder: any Decoder) throws {
    let v = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      ownerUserID: v.decode(UserID.self, forKey: .ownerUserID),
      targetUserID: v.decode(UserID.self, forKey: .targetUserID),
      value: v.decodeIfPresent(ContactAlias.self, forKey: .value))
  }
}
