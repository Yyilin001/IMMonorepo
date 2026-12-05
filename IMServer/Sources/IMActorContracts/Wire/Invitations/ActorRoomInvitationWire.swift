import Foundation
import IMCore

/// 敏感的持有者凭据材料只出现在协调器通道中，绝不进入所有者命令。
public struct ActorInviteSecretWire: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { "<redacted-group-invite-secret>" }
    public var debugDescription: String { description }
}
/// 持有者密钥的 SHA-256 摘要；其类型可防止与密钥本身混用。
public struct ActorInviteTokenDigestWire: Codable, Equatable, Sendable {
    public let bytes: Data
    public init(bytes: Data) { self.bytes = bytes }
}

public struct ActorActiveGroupInvitesQueryWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public init(roomID: RoomID, actorUserID: UserID) { self.roomID = roomID; self.actorUserID = actorUserID }
}
public struct ActorPendingGroupJoinsQueryWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let reviewerUserID: UserID
    public let cursor: String?
    public let pageSize: Int
    public init(roomID: RoomID, reviewerUserID: UserID, cursor: String?, pageSize: Int) {
        self.roomID = roomID; self.reviewerUserID = reviewerUserID; self.cursor = cursor; self.pageSize = pageSize
    }
}
/// 仅在协调器将摘要解析到此房间并确认就绪后调用。
public struct ActorResolvedInvitePreviewQueryWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let inviteID: GroupInviteID
    public let applicantUserID: UserID
    public let tokenDigest: ActorInviteTokenDigestWire
    public init(roomID: RoomID, inviteID: GroupInviteID, applicantUserID: UserID, tokenDigest: ActorInviteTokenDigestWire) {
        self.roomID = roomID; self.inviteID = inviteID; self.applicantUserID = applicantUserID; self.tokenDigest = tokenDigest
    }
}
public enum RoomInvitationQuery: Codable, Equatable, Sendable {
    case active(ActorActiveGroupInvitesQueryWire)
    case pending(ActorPendingGroupJoinsQueryWire)
    case resolvedPreview(ActorResolvedInvitePreviewQueryWire)
    case preflightCreation(ActorInviteCreatePersistenceWire)
    case reservedObservation(ActorGroupJoinQuotaIntentWire)
    case reservedSubmissionResponse(ActorReservedSubmissionResponseQueryWire)
    public var roomID: RoomID {
        switch self {
        case .active(let v): v.roomID
        case .pending(let v): v.roomID
        case .resolvedPreview(let v): v.roomID
        case .preflightCreation(let v): v.roomID
        case .reservedObservation(let v): v.roomID
        case .reservedSubmissionResponse(let v): v.intent.roomID
        }
    }
    public var actorUserID: UserID {
        switch self {
        case .active(let v): v.actorUserID
        case .pending(let v): v.reviewerUserID
        case .resolvedPreview(let v): v.applicantUserID
        case .preflightCreation(let v): v.actorUserID
        case .reservedObservation(let v): v.applicantUserID
        case .reservedSubmissionResponse(let v): v.intent.applicantUserID
        }
    }
    public var retryPolicy: RoomReplayPolicy { .readOnly }
}

/// 面向网关的未知房间操作仍由控制协调器处理。
public struct ActorInvitePreviewBySecretWire: Codable, Equatable, Sendable {
    public let applicantUserID: UserID
    public let secret: ActorInviteSecretWire
    public init(applicantUserID: UserID, secret: ActorInviteSecretWire) { self.applicantUserID = applicantUserID; self.secret = secret }
}
public struct ActorInvitationPublicIdentityWire: Codable, Equatable, Sendable {
    public let userID: UserID
    public let handle: String
    public let displayName: String
    public let accountKind: AccountKind
    public init(userID: UserID, handle: String, displayName: String, accountKind: AccountKind) {
        self.userID = userID; self.handle = handle; self.displayName = displayName; self.accountKind = accountKind
    }
}
public struct ActorGroupInviteLinkWire: Codable, Equatable, Sendable {
    public let inviteID: GroupInviteID
    public let roomID: RoomID
    public let roomTitle: String
    public let secret: ActorInviteSecretWire
    public let state: GroupInviteState
    public let expiresAt: Date
    public let maximumApprovedUses: Int
    public let approvedUseCount: Int
    public let createdAt: Date
    public init(inviteID: GroupInviteID, roomID: RoomID, roomTitle: String, secret: ActorInviteSecretWire, state: GroupInviteState, expiresAt: Date, maximumApprovedUses: Int, approvedUseCount: Int, createdAt: Date) {
        self.inviteID = inviteID; self.roomID = roomID; self.roomTitle = roomTitle; self.secret = secret
        self.state = state; self.expiresAt = expiresAt; self.maximumApprovedUses = maximumApprovedUses
        self.approvedUseCount = approvedUseCount; self.createdAt = createdAt
    }
}
public struct ActorGroupInvitePreviewWire: Codable, Equatable, Sendable {
    public let inviteID: GroupInviteID
    public let roomID: RoomID
    public let roomTitle: String
    public let expiresAt: Date
    public let requestState: GroupJoinRequestState?
    public let requestID: GroupJoinRequestID?
    public let isAlreadyMember: Bool
    public init(inviteID: GroupInviteID, roomID: RoomID, roomTitle: String, expiresAt: Date, requestState: GroupJoinRequestState?, requestID: GroupJoinRequestID?, isAlreadyMember: Bool) {
        self.inviteID = inviteID; self.roomID = roomID; self.roomTitle = roomTitle; self.expiresAt = expiresAt
        self.requestState = requestState; self.requestID = requestID; self.isAlreadyMember = isAlreadyMember
    }
}
public struct ActorGroupJoinRequestWire: Codable, Equatable, Sendable {
    public let requestID: GroupJoinRequestID
    public let inviteID: GroupInviteID
    public let roomID: RoomID
    public let applicant: ActorInvitationPublicIdentityWire
    public let note: String?
    public let state: GroupJoinRequestState
    public let resumableDecisionOperationID: GroupJoinDecisionOperationID?
    public let createdAt: Date
    public let decidedAt: Date?
    public init(requestID: GroupJoinRequestID, inviteID: GroupInviteID, roomID: RoomID, applicant: ActorInvitationPublicIdentityWire, note: String?, state: GroupJoinRequestState, resumableDecisionOperationID: GroupJoinDecisionOperationID?, createdAt: Date, decidedAt: Date?) {
        self.requestID = requestID; self.inviteID = inviteID; self.roomID = roomID; self.applicant = applicant
        self.note = note; self.state = state; self.resumableDecisionOperationID = resumableDecisionOperationID
        self.createdAt = createdAt; self.decidedAt = decidedAt
    }
}
public struct ActorGroupJoinRequestPageWire: Codable, Equatable, Sendable {
    public let requests: [ActorGroupJoinRequestWire]
    public let nextCursor: String?
    public init(requests: [ActorGroupJoinRequestWire], nextCursor: String?) {
        self.requests = requests; self.nextCursor = nextCursor
    }
}
public enum ActorGroupInvitePreviewPersistenceOutcomeWire: Codable, Equatable, Sendable {
    case available(ActorGroupInvitePreviewWire)
    case unavailable
}
public enum ActorGroupJoinSubmissionOutcomeWire: Codable, Equatable, Sendable {
    case submitted(ActorGroupJoinRequestRecordWire)
    case alreadyPending(ActorGroupJoinRequestRecordWire)
    case alreadyMember(ActorGroupInvitePreviewWire)
    case rejected(ActorGroupJoinRequestRecordWire)
    case cancelled(ActorGroupJoinRequestRecordWire)
    case unavailable
    case rateLimited
}
public enum ActorGroupJoinDecisionOutcomeWire: Codable, Equatable, Sendable {
    case approved(ActorGroupJoinRequestWire)
    case rejected(ActorGroupJoinRequestWire)
    case alreadyDecided(ActorGroupJoinRequestWire)
    case conflict
    case memberLimitReached
    case rateLimited(retryAfterSeconds: Int)
    case unavailable
}
public enum RoomInvitationResult: Codable, Equatable, Sendable {
    case failure(ActorInvitationErrorWire)
    case created(ActorGroupInviteLinkWire)
    case createdStored(ActorStoredGroupInviteWire)
    case active([ActorGroupInviteLinkWire])
    case activeStored([ActorStoredGroupInviteWire])
    case revoked
    case preview(ActorGroupInvitePreviewWire?)
    case resolvedPreview(ActorGroupInvitePreviewPersistenceOutcomeWire)
    case pending(ActorGroupJoinRequestPageWire)
    case pendingRecords(ActorGroupJoinRequestRecordPageWire)
    case decided(ActorGroupJoinDecisionOutcomeWire)
    case approval(ActorGroupJoinApprovalPersistenceOutcomeWire)
    case rejection(ActorGroupJoinDecisionPreparationOutcomeWire)
    case cancelled(ActorGroupJoinRequestWire)
    case cancelledRecord(ActorGroupJoinRequestRecordWire)
    case reservedObservation(ActorGroupJoinOwnerSubmissionWire?)
    case reservedSubmission(ActorGroupJoinOwnerSubmissionWire)
    case preflightStored(ActorStoredGroupInviteWire?)
    case submission(ActorGroupJoinSubmissionOutcomeWire)
}
public enum ActorInvitationCoordinatorResult: Codable, Equatable, Sendable {
    case preview(ActorGroupInvitePreviewWire?)
    case submission(ActorGroupJoinSubmissionOutcomeWire)
    case prepared(ActorInviteCreationIntentWire)
    case finalized
    case location(ActorInviteLocationWire?)
    case readyInvites([GroupInviteID])
}
public enum ActorInvitationErrorWire: String, Codable, Error, Equatable, Sendable {
    case invalidConfiguration, invalidRequest, roomNotFound, inviteNotFound, requestNotFound
    case permissionDenied, rateLimited, conflict, creationExpired, ownerChanged, corruptPersistenceState
    case invalidSecret, invalidLink, invalidPreview, invalidGroupJoinRequest
    case directoryConflict, ownerResultMismatch
}

/// 跨分片邀请创建回执使用精确的 PostgreSQL 时间戳绑定。
public struct ActorInvitePersistedTimesWire: Codable, Equatable, Sendable {
    public let createdAtMicroseconds: Int64
    public let expiresAtMicroseconds: Int64
    public init(createdAtMicroseconds: Int64, expiresAtMicroseconds: Int64) {
        self.createdAtMicroseconds = createdAtMicroseconds
        self.expiresAtMicroseconds = expiresAtMicroseconds
    }
}

/// 传给所有者的固定控制意图；网关不能选择其中任何初始值。
public struct ActorInviteCreatePersistenceWire: Codable, Equatable, Sendable {
    public let inviteID: GroupInviteID
    public let roomID: RoomID
    public let actorUserID: UserID
    public let operationID: GroupInviteOperationID
    public let tokenDigest: ActorInviteTokenDigestWire
    public let requestedLifetimeSeconds: Int
    public let expiresAt: Date
    public let maximumApprovedUses: Int
    public let maximumActiveInvitesPerRoom: Int
    public let createdAt: Date
    public let evaluatedAt: Date
    public let persistedTimes: ActorInvitePersistedTimesWire?
    public init(inviteID: GroupInviteID, roomID: RoomID, actorUserID: UserID, operationID: GroupInviteOperationID, tokenDigest: ActorInviteTokenDigestWire, requestedLifetimeSeconds: Int, expiresAt: Date, maximumApprovedUses: Int, maximumActiveInvitesPerRoom: Int, createdAt: Date, evaluatedAt: Date, persistedTimes: ActorInvitePersistedTimesWire? = nil) {
        self.inviteID = inviteID; self.roomID = roomID; self.actorUserID = actorUserID; self.operationID = operationID
        self.tokenDigest = tokenDigest; self.requestedLifetimeSeconds = requestedLifetimeSeconds; self.expiresAt = expiresAt
        self.maximumApprovedUses = maximumApprovedUses; self.maximumActiveInvitesPerRoom = maximumActiveInvitesPerRoom
        self.createdAt = createdAt; self.evaluatedAt = evaluatedAt; self.persistedTimes = persistedTimes
    }
}
public struct ActorInviteCreationIntentWire: Codable, Equatable, Sendable {
    public let request: ActorInviteCreatePersistenceWire
    public let isReady: Bool
    public init(request: ActorInviteCreatePersistenceWire, isReady: Bool) { self.request = request; self.isReady = isReady }
}
public struct ActorInviteLocationWire: Codable, Equatable, Sendable {
    public let inviteID: GroupInviteID
    public let roomID: RoomID
    public init(inviteID: GroupInviteID, roomID: RoomID) { self.inviteID = inviteID; self.roomID = roomID }
}
public struct ActorStoredGroupInviteWire: Codable, Equatable, Sendable {
    public let inviteID: GroupInviteID
    public let roomID: RoomID
    public let roomTitle: String
    public let createdByUserID: UserID
    public let creationOperationID: GroupInviteOperationID
    public let state: GroupInviteState
    public let expiresAt: Date
    public let maximumApprovedUses: Int
    public let approvedUseCount: Int
    public let createdAt: Date
    public let persistedTimes: ActorInvitePersistedTimesWire?
    public init(inviteID: GroupInviteID, roomID: RoomID, roomTitle: String, createdByUserID: UserID, creationOperationID: GroupInviteOperationID, state: GroupInviteState, expiresAt: Date, maximumApprovedUses: Int, approvedUseCount: Int, createdAt: Date, persistedTimes: ActorInvitePersistedTimesWire? = nil) {
        self.inviteID = inviteID; self.roomID = roomID; self.roomTitle = roomTitle; self.createdByUserID = createdByUserID
        self.creationOperationID = creationOperationID; self.state = state; self.expiresAt = expiresAt
        self.maximumApprovedUses = maximumApprovedUses; self.approvedUseCount = approvedUseCount; self.createdAt = createdAt; self.persistedTimes = persistedTimes
    }
}
public struct ActorGroupJoinRequestRecordWire: Codable, Equatable, Sendable {
    public let requestID: GroupJoinRequestID
    public let inviteID: GroupInviteID
    public let roomID: RoomID
    public let applicant: ActorInvitationPublicIdentityWire
    public let note: String?
    public let state: GroupJoinRequestState
    public let decisionOperationID: GroupJoinDecisionOperationID?
    public let decidedByUserID: UserID?
    public let createdAt: Date
    public let decidedAt: Date?
    public init(requestID: GroupJoinRequestID, inviteID: GroupInviteID, roomID: RoomID, applicant: ActorInvitationPublicIdentityWire, note: String?, state: GroupJoinRequestState, decisionOperationID: GroupJoinDecisionOperationID?, decidedByUserID: UserID?, createdAt: Date, decidedAt: Date?) {
        self.requestID = requestID; self.inviteID = inviteID; self.roomID = roomID; self.applicant = applicant
        self.note = note; self.state = state; self.decisionOperationID = decisionOperationID
        self.decidedByUserID = decidedByUserID; self.createdAt = createdAt; self.decidedAt = decidedAt
    }
}
public struct ActorGroupJoinRequestRecordPageWire: Codable, Equatable, Sendable {
    public let requests: [ActorGroupJoinRequestRecordWire]
    public let nextCursor: String?
    public init(requests: [ActorGroupJoinRequestRecordWire], nextCursor: String?) { self.requests = requests; self.nextCursor = nextCursor }
}
public enum ActorGroupJoinApprovalPersistenceOutcomeWire: Codable, Equatable, Sendable {
    case approved(ActorGroupJoinRequestRecordWire)
    case alreadyDecided(ActorGroupJoinRequestRecordWire)
    case conflict, memberLimitReached
    case rateLimited(retryAfterSeconds: Int)
    case unavailable
}
public enum ActorGroupJoinDecisionPreparationOutcomeWire: Codable, Equatable, Sendable {
    case rejected(ActorGroupJoinRequestRecordWire)
    case alreadyApproved(ActorGroupJoinRequestRecordWire)
    case alreadyRejected(ActorGroupJoinRequestRecordWire)
    case decisionConflict, inviteExhausted
}

/// 控制侧预留的全局配额意图只发送给已解析出的房间所有者。
public enum ActorGroupJoinQuotaPhaseWire: String, Codable, Equatable, Sendable {
    case held, tracking, denied, terminal
}
public enum ActorGroupJoinQuotaOutcomeWire: String, Codable, Equatable, Sendable {
    case pending, approved, rejected, cancelled
    case alreadyMember = "already_member"
    case unavailable, rateLimited = "rate_limited", permissionDenied = "permission_denied"
}
public struct ActorGroupJoinQuotaIntentWire: Codable, Equatable, Sendable {
    public let applicantUserID: UserID
    public let operationID: GroupJoinRequestOperationID
    public let requestID: GroupJoinRequestID
    public let roomID: RoomID
    public let inviteID: GroupInviteID
    public let tokenDigest: ActorInviteTokenDigestWire
    public let note: String?
    public let maximumPendingPerInvite: Int
    public let generation: Int64
    public let phase: ActorGroupJoinQuotaPhaseWire
    public let outcome: ActorGroupJoinQuotaOutcomeWire?
    public let targetRequestID: GroupJoinRequestID?
    public let createdAt: Date
    public let attemptCreatedAt: Date
    public let updatedAt: Date
    public let nextCheckAt: Date
    public let leaseToken: UUID?
    public let leaseUntil: Date?
    public let attemptCount: Int64
    public init(applicantUserID: UserID, operationID: GroupJoinRequestOperationID, requestID: GroupJoinRequestID,
                roomID: RoomID, inviteID: GroupInviteID, tokenDigest: ActorInviteTokenDigestWire,
                note: String?, maximumPendingPerInvite: Int, generation: Int64,
                phase: ActorGroupJoinQuotaPhaseWire, outcome: ActorGroupJoinQuotaOutcomeWire?,
                targetRequestID: GroupJoinRequestID?, createdAt: Date, attemptCreatedAt: Date,
                updatedAt: Date, nextCheckAt: Date, leaseToken: UUID?, leaseUntil: Date?, attemptCount: Int64) {
        self.applicantUserID = applicantUserID; self.operationID = operationID; self.requestID = requestID
        self.roomID = roomID; self.inviteID = inviteID; self.tokenDigest = tokenDigest; self.note = note
        self.maximumPendingPerInvite = maximumPendingPerInvite; self.generation = generation
        self.phase = phase; self.outcome = outcome; self.targetRequestID = targetRequestID
        self.createdAt = createdAt; self.attemptCreatedAt = attemptCreatedAt; self.updatedAt = updatedAt
        self.nextCheckAt = nextCheckAt; self.leaseToken = leaseToken; self.leaseUntil = leaseUntil
        self.attemptCount = attemptCount
    }
}
public struct ActorGroupJoinOwnerSubmissionWire: Codable, Equatable, Sendable {
    public let outcome: ActorGroupJoinQuotaOutcomeWire
    public let targetRequestID: GroupJoinRequestID?
    public let wasInserted: Bool
    public init(outcome: ActorGroupJoinQuotaOutcomeWire, targetRequestID: GroupJoinRequestID?, wasInserted: Bool) {
        self.outcome = outcome; self.targetRequestID = targetRequestID; self.wasInserted = wasInserted
    }
}
public struct ActorReservedSubmissionResponseQueryWire: Codable, Equatable, Sendable {
    public let intent: ActorGroupJoinQuotaIntentWire
    public let observed: ActorGroupJoinOwnerSubmissionWire
    public init(intent: ActorGroupJoinQuotaIntentWire, observed: ActorGroupJoinOwnerSubmissionWire) {
        self.intent = intent
        self.observed = observed
    }
}
