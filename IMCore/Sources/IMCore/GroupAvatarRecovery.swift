import Foundation

public struct GroupAvatarRecoveryRequest: Equatable, Codable, Sendable {
    public enum Action: String, Codable, Sendable { case query, closeIfAbsent }
    public let command: GroupAvatarCommand
    public let action: Action
    public init(command: GroupAvatarCommand, action: Action) { self.command = command; self.action = action }
}

public enum GroupAvatarRecoveryResult: Equatable, Codable, Sendable {
    case committed(GroupAvatarChange)
    case closed
    case unresolved
    case idempotencyConflict
}

/// A negative result is bound to the original command, just like its positive receipt.
public struct GroupAvatarRecoveryResponse: Equatable, Codable, Sendable {
    public let actorUserID: UserID
    public let deviceID: DeviceID
    public let request: GroupAvatarRecoveryRequest
    public let result: GroupAvatarRecoveryResult
    public init(actorUserID: UserID, deviceID: DeviceID, request: GroupAvatarRecoveryRequest, result: GroupAvatarRecoveryResult) throws {
        guard actorUserID.uuidValue != nil, deviceID.uuidValue != nil else { throw CoreError.invalidIdentifier }
        if case .committed(let change) = result {
            _ = try GroupAvatarCommandResponse(actorUserID: actorUserID, deviceID: deviceID, command: request.command, outcome: .committed(change))
        }
        guard request.action != .closeIfAbsent || result != .unresolved else { throw RevisionValidationError.outOfRange }
        self.actorUserID = actorUserID; self.deviceID = deviceID; self.request = request; self.result = result
    }
    private enum CodingKeys: String, CodingKey { case actorUserID, deviceID, request, result }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(actorUserID: values.decode(UserID.self, forKey: .actorUserID),
                      deviceID: values.decode(DeviceID.self, forKey: .deviceID),
                      request: values.decode(GroupAvatarRecoveryRequest.self, forKey: .request),
                      result: values.decode(GroupAvatarRecoveryResult.self, forKey: .result))
    }
}
