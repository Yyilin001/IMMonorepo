import Foundation
import IMCore

/// One foreground subscription generation. Send `viewID` when subscribing,
/// and renew before `renewBy`; an old page nonce cannot authorize a new page.
public struct AuthorPresentationView: Equatable, Sendable {
    public let streamID: UUID
    public let viewID: UUID
    public let messageRoomIDs: [RoomID]
    public let renewBy: ContinuousClock.Instant
    let started: ContinuousClock.Instant
}

/// Deliberately not Codable: neither presentation access nor object capability
/// belongs in a durable message projection. Consumers must preserve deadlines.
public enum ReceivedAuthorPresentationEntry: Sendable {
    case presentation(AuthorizedProfilePresentation, avatar: ResourceAvatarAccess?,
                      presentationDeadline: ContinuousClock.Instant, avatarDeadline: ContinuousClock.Instant?)
    case unavailable(PresentationDenial, until: ContinuousClock.Instant)
    case retryable(ProfileViewLookupKey, notBefore: ContinuousClock.Instant)
}

public struct ReceivedAuthorPresentationDelta: Sendable {
    public let view: AuthorPresentationView
    public let sequence: UInt64
    public let entries: [ReceivedAuthorPresentationEntry]
}

/// Account/device-local receiver. The transport must bind a negotiated stream
/// ID to its authenticated connection, create a view before subscribing, and
/// stop that view on background, unsubscribe, privacy invalidation or logout.
/// Receiving a delta does not mutate message storage or start image downloads.
struct AuthorPresentationReceivingState: Sendable {
    private let actorUserID: UserID
    private let deviceID: DeviceID
    private var current: AuthorPresentationView?
    private var lastSequence: UInt64 = 0
    private var closed = false

    init(actorUserID: UserID, deviceID: DeviceID) {
        self.actorUserID = actorUserID; self.deviceID = deviceID
    }

    mutating func beginView(streamID: UUID, messageRoomIDs: [RoomID]) throws -> AuthorPresentationView {
        try beginView(streamID: streamID, messageRoomIDs: messageRoomIDs, at: .now)
    }

    mutating func endView(_ view: AuthorPresentationView) {
        guard current == view else { return }
        current = nil; lastSequence = 0
    }

    mutating func close() { closed = true; current = nil; lastSequence = 0 }

    mutating func receive(_ bytes: Data, for view: AuthorPresentationView) throws -> ReceivedAuthorPresentationDelta? {
        try receive(bytes, for: view, at: .now)
    }

    mutating func beginView(streamID: UUID, messageRoomIDs: [RoomID], at instant: ContinuousClock.Instant) throws -> AuthorPresentationView {
        guard !closed else { throw ProfilePresentationError.inactive }
        _ = try AuthorPresentationStart(streamID: streamID, viewID: UUID(), messageRoomIDs: messageRoomIDs)
        let view = AuthorPresentationView(streamID: streamID, viewID: UUID(), messageRoomIDs: messageRoomIDs,
            renewBy: instant + .milliseconds(AuthorPresentationDelta.maximumViewAgeMilliseconds), started: instant)
        current = view; lastSequence = 0
        return view
    }

    mutating func receive(_ bytes: Data, for view: AuthorPresentationView,
                 at instant: ContinuousClock.Instant) throws -> ReceivedAuthorPresentationDelta? {
        guard current == view, instant >= view.started, instant < view.renewBy else { return nil }
        let delta = try AuthorPresentationDelta.decode(bytes)
        return try receive(delta, for: view, at: instant)
    }

    // The inbox has already bounded and decoded the payload to check its
    // connection identity. Reuse that immutable validated value; all local
    // view, recipient, ordering and monotonic lease checks still happen here.
    mutating func receive(_ delta: AuthorPresentationDelta, for view: AuthorPresentationView,
                          at instant: ContinuousClock.Instant) throws -> ReceivedAuthorPresentationDelta? {
        guard current == view, instant >= view.started, instant < view.renewBy else { return nil }
        guard delta.streamID == view.streamID, delta.viewID == view.viewID,
              delta.actorUserID == actorUserID, delta.deviceID == deviceID else {
            throw ProfilePresentationError.invalidResponse
        }
        guard delta.sequence > lastSequence else { return nil }
        // The server's nonce acceptance occurs after our local start. Its
        // elapsed monotonic duration removes already elapsed server time, but
        // leaves initial outbound delay, queues after preparation and inbound
        // delay in the deduction. No synchronized wall clocks are required.
        let age = view.started.duration(to: instant)
        let serverAge = Duration.milliseconds(delta.serverViewAgeMilliseconds)
        guard serverAge <= age else { throw ProfilePresentationError.invalidResponse }
        let transit = age - serverAge
        var entries: [ReceivedAuthorPresentationEntry] = []
        for result in delta.batch.results {
            switch result {
            case .presentation(let value, let avatar):
                guard let presentationDeadline = deadline(value.lease.validUntilUnixMilliseconds,
                    serverNow: delta.batch.serverNowUnixMilliseconds, age: transit, at: instant) else { continue }
                let avatarDeadline = avatar?.plan.flatMap { deadline($0.expiresAtUnixMilliseconds,
                    serverNow: delta.batch.serverNowUnixMilliseconds, age: transit, at: instant) }
                entries.append(.presentation(value, avatar: avatarDeadline == nil ? avatar?.withoutDownloadPlan() : avatar,
                    presentationDeadline: presentationDeadline, avatarDeadline: avatarDeadline))
            case .unavailable(let denial):
                let remaining = Duration.seconds(30) - age
                if remaining > .zero { entries.append(.unavailable(denial, until: instant + remaining)) }
            case .retryable(let key):
                guard let delay = delta.retryAfterMilliseconds else { throw ProfilePresentationError.invalidResponse }
                // Traffic backoff may be longer than necessary; unlike a lease,
                // waiting the full interval cannot extend any display authority.
                entries.append(.retryable(key, notBefore: instant + .milliseconds(delay)))
            }
        }
        lastSequence = delta.sequence
        return .init(view: view, sequence: delta.sequence, entries: entries)
    }

    private func deadline(_ expires: Int64, serverNow: Int64, age: Duration,
                          at instant: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        let delta = expires.subtractingReportingOverflow(serverNow)
        guard !delta.overflow, (1...PresentationAccessLease.maximumLifetimeMilliseconds).contains(delta.partialValue) else { return nil }
        let remaining = Duration.milliseconds(delta.partialValue) - age
        return remaining > .zero ? instant + remaining : nil
    }
}

/// Standalone account-scoped receiver. The TLS reader uses the same validation
/// state synchronously, so parsing never suspends its connection lifecycle.
public actor AuthorPresentationReceiver {
    private var state: AuthorPresentationReceivingState
    public init(actorUserID: UserID, deviceID: DeviceID) {
        state = .init(actorUserID: actorUserID, deviceID: deviceID)
    }
    public func beginView(streamID: UUID, messageRoomIDs: [RoomID]) throws -> AuthorPresentationView {
        try state.beginView(streamID: streamID, messageRoomIDs: messageRoomIDs)
    }
    public func endView(_ view: AuthorPresentationView) { state.endView(view) }
    public func close() { state.close() }
    public func receive(_ bytes: Data, for view: AuthorPresentationView) throws -> ReceivedAuthorPresentationDelta? {
        try state.receive(bytes, for: view)
    }
    func beginView(streamID: UUID, messageRoomIDs: [RoomID], at instant: ContinuousClock.Instant) throws -> AuthorPresentationView {
        try state.beginView(streamID: streamID, messageRoomIDs: messageRoomIDs, at: instant)
    }
    func receive(_ bytes: Data, for view: AuthorPresentationView,
                 at instant: ContinuousClock.Instant) throws -> ReceivedAuthorPresentationDelta? {
        try state.receive(bytes, for: view, at: instant)
    }
}
