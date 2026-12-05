import Foundation
import IMActorContracts
import IMCore

public enum ActorAdministrationWireError: Error, Equatable, Sendable {
    case invalidPermissionList
    case invalidDate
    case invalidPageLimit
    case invalidRetryAfter
    case trustedActionOnUserLane
}

func actorSortedPermissions(_ values: Set<GroupPermission>) -> [GroupPermission] {
    values.sorted { $0.rawValue < $1.rawValue }
}

func actorValidateDate(_ value: Date) throws {
    guard value.timeIntervalSince1970.isFinite else {
        throw ActorAdministrationWireError.invalidDate
    }
}

extension ActorTrustedSafetyWire {
    public init(_ request: TrustedSafetyRoomControl) {
        self.init(roomID: request.roomID, operationID: request.operationID,
                  action: request.action, messageID: nil, expectedMessageRevision: nil,
                  reasonCode: request.reasonCode.rawValue)
    }

    public init(_ request: TrustedSafetyModeration) {
        self.init(roomID: request.roomID, operationID: request.operationID,
                  action: request.action, messageID: request.messageID,
                  expectedMessageRevision: request.expectedMessageRevision,
                  reasonCode: request.reasonCode.rawValue)
    }

    public func trustedModeration() throws -> TrustedSafetyModeration {
        if let revision = expectedMessageRevision {
            guard revision > 0, revision <= UInt64(Int64.max) else {
                throw RevisionValidationError.outOfRange
            }
        }
        return try .init(roomID: roomID, operationID: operationID, action: action,
                         messageID: messageID, expectedMessageRevision: expectedMessageRevision,
                         reasonCode: ModerationReasonCode(reasonCode))
    }

    public func trustedRoomControl() throws -> TrustedSafetyRoomControl {
        guard messageID == nil, expectedMessageRevision == nil else {
            throw ModerationValidationError.invalidActionShape
        }
        return try .init(roomID: roomID, operationID: operationID, action: action,
                         reasonCode: ModerationReasonCode(reasonCode))
    }
}

extension ActorGroupNicknameUpdateWire {
    /// 在把既有的参数式 API 调用传给远程执行器前，先校验输入。
    public func validateForDomain() throws {
        guard let initialRevision = ProfileRevision(rawValue: 1) else {
            throw RevisionValidationError.outOfRange
        }
        _ = try GroupMemberPresentation(roomID: roomID, userID: actorUserID,
                                           groupNickname: nickname, revision: initialRevision)
    }
}

extension ActorGroupNicknamesQueryWire {
    public func validateForDomain() throws {
        guard (1...500).contains(limit) else { throw ActorAdministrationWireError.invalidPageLimit }
    }
}
