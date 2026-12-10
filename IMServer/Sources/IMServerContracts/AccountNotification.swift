import Foundation
import IMCore

/// Durable notification responsibility, not message content or permission to read it.
public struct AccountNotification: Sendable {
    public let userID: UserID
    public let eventID: UUID
    public let messageID: MessageID
    public let roomID: RoomID
    public let roomSequence: UInt64
    public let membershipRevision: UInt64
    public let senderID: UserID
    public let isMention: Bool
    public let createdAt: Date
    public init(userID: UserID, eventID: UUID, messageID: MessageID, roomID: RoomID,
                roomSequence: UInt64, membershipRevision: UInt64, senderID: UserID,
                isMention: Bool, createdAt: Date) {
        self.userID = userID; self.eventID = eventID; self.messageID = messageID; self.roomID = roomID
        self.roomSequence = roomSequence; self.membershipRevision = membershipRevision
        self.senderID = senderID; self.isMention = isMention; self.createdAt = createdAt
    }
}
public struct AccountNotificationLease: Sendable {
    public let notification: AccountNotification
    public let token: UUID
    public let expiresAt: Date
    public let attempt: Int
    public init(notification: AccountNotification, token: UUID, expiresAt: Date, attempt: Int) {
        self.notification = notification; self.token = token; self.expiresAt = expiresAt; self.attempt = attempt
    }
}
public protocol AccountNotificationStoring: Sendable {
    func expire(now: Date, limit: Int) async throws -> Int
    func claim(now: Date, limit: Int) async throws -> [AccountNotificationLease]
    func complete(_ lease: AccountNotificationLease, now: Date) async throws -> Bool
    func complete(_ leases: [AccountNotificationLease], now: Date) async throws -> Int
    func retry(_ lease: AccountNotificationLease, now: Date, after: TimeInterval) async throws
}

extension AccountNotificationStoring {
    public func complete(_ leases: [AccountNotificationLease], now: Date) async throws -> Int {
        var completed = 0
        for lease in leases {
            if try await complete(lease, now: now) {
                completed += 1
            }
        }
        return completed
    }
}

/// Reserved alert delivery boundary. A future implementation must durably plan
/// per-device work, recheck membership/read/mute/account/device eligibility and
/// bind endpoint generation. No online-room subscription is an eligibility test.
/// Returning accepted means durable downstream responsibility, never device display.
/// Implementations must be idempotent by (userID,eventID), respect cancellation,
/// and impose a bounded network deadline. APNs credentials alone do not enable this.
public protocol AccountNotificationDelivering: Sendable {
    func deliver(_ notification: AccountNotification) async throws -> AccountNotificationOutcome
}
public enum AccountNotificationOutcome: Sendable { case accepted, suppressed, retry }
public enum AccountNotificationLimits {
    public static let lifetime: TimeInterval = 24 * 60 * 60
}
