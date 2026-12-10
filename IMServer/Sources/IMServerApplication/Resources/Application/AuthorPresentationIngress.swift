import IMServerContracts
import Foundation
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf
import Synchronization

/// Synchronous, bounded handoff from committed-message delivery to the optional
/// dispatcher. One owned consumer exists for this whole process, never one Task
/// per recipient. Call close before closing the dispatcher or its dependencies.
public final class AuthorPresentationIngress: Sendable {
    public struct Configuration: Sendable {
        public let maximumOffers, maximumKeys, maximumChargedBytes: Int
        public let lifetime: Duration
        public init(maximumOffers: Int = 256, maximumKeys: Int = 1_024,
                    maximumChargedBytes: Int = 256 * 1_024, lifetime: Duration = .milliseconds(500)) throws {
            guard (1...256).contains(maximumOffers), (1...1_024).contains(maximumKeys),
                  (192...262_144).contains(maximumChargedBytes), lifetime > .zero,
                  lifetime <= .milliseconds(500) else { throw ResourceProviderError.configurationInvalid }
            self.maximumOffers = maximumOffers; self.maximumKeys = maximumKeys
            self.maximumChargedBytes = maximumChargedBytes; self.lifetime = lifetime
        }
    }
    struct Offer: Sendable {
        let connectionID: UUID, viewID: UUID
        let roomID: RoomID
        var authors: [UserID]
        let deadline: ContinuousClock.Instant
        // Admission charge for fixed identities and bounded UUID author values;
        // object/allocator overhead is additionally bounded by offer/key counts.
        var charge: Int { 128 + authors.count * 64 }
        func matches(connectionID: UUID, roomID: RoomID, viewID: UUID) -> Bool {
            self.connectionID == connectionID && self.roomID == roomID && self.viewID == viewID
        }
    }
    public struct Statistics: Sendable {
        public let pendingOffers, retainedKeys, chargedBytes, activeConsumers: Int
        public let rejected, expired: Int
        public let pendingChanges: Int
        public let pendingRoomResets: Int
        public let resetPending: Bool
        public let closed: Bool
    }
    private enum Work: Sendable {
        case message(Offer), nickname(AuthorGroupNicknameChange), roomReset(RoomID), reset
        var keys: Int { switch self { case .message(let offer): offer.authors.count; case .nickname, .roomReset: 1; case .reset: 0 } }
        var charge: Int { switch self { case .message(let offer): offer.charge; case .nickname, .roomReset: 192; case .reset: 0 } }
    }
    private struct State: Sendable {
        var queue: [Offer] = []
        var changes: [AuthorGroupNicknameChange] = []
        var roomResets: Set<RoomID> = []
        var resetPending = false
        var active = false, closed = false
        var keys = 0, bytes = 0, rejected = 0, expired = 0
    }
    private final class SharedState: Sendable { let value = Mutex(State()) }
    private let state: SharedState
    private let configuration: Configuration
    private let signal: AsyncStream<Void>.Continuation
    private let worker: Task<Void, Never>

    public convenience init(configuration: Configuration, dispatcher: AuthorPresentationDispatcher) {
        self.init(configuration: configuration, consume: { offer in
            _ = await dispatcher.offer(connectionID: offer.connectionID, roomID: offer.roomID,
                viewID: offer.viewID, authors: offer.authors, deadline: offer.deadline)
        }, consumeChange: { await dispatcher.groupNicknameDidChange($0) },
        consumeRoomReset: { await dispatcher.resetVisibleProfiles(roomID: $0) },
        recoverOverflow: { await dispatcher.resetVisibleProfiles() })
    }

    init(configuration: Configuration, consume: @escaping @Sendable (Offer) async -> Void,
         consumeChange: @escaping @Sendable (AuthorGroupNicknameChange) async -> Void = { _ in },
         consumeRoomReset: @escaping @Sendable (RoomID) async -> Void = { _ in },
         recoverOverflow: @escaping @Sendable () async -> Void = {}) {
        self.configuration = configuration
        let state = SharedState(); self.state = state
        let (stream, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.signal = signal
        // Capture state, not self; the owner explicitly cancels and drains this
        // task. The wake stream retains at most one empty signal.
        worker = Task {
            for await _ in stream {
                while !Task.isCancelled {
                    let next = state.value.withLock { state -> Work? in
                        guard !state.closed else { return nil }
                        let next: Work
                        if state.resetPending { state.resetPending = false; next = .reset }
                        else if let room = state.roomResets.first { state.roomResets.remove(room); next = .roomReset(room) }
                        else if !state.changes.isEmpty { next = .nickname(state.changes.removeFirst()) }
                        else if !state.queue.isEmpty { next = .message(state.queue.removeFirst()) }
                        else { return nil }
                        state.active = true
                        return next
                    }
                    guard let next else { break }
                    switch next {
                    case .message(let offer):
                        if offer.deadline > .now { await consume(offer) }
                        else { state.value.withLock { $0.expired += 1 } }
                    case .nickname(let change): await consumeChange(change)
                    case .roomReset(let room): await consumeRoomReset(room)
                    case .reset: await recoverOverflow()
                    }
                    // Actual consumption, including non-cooperative suspension,
                    // owns its charged capacity until it really returns.
                    state.value.withLock {
                        $0.active = false; $0.keys -= next.keys; $0.bytes -= next.charge
                    }
                }
            }
        }
    }

    /// Input is derived only from already authorized body delivery. There is no
    /// authorization cache here; the dispatcher reader must authorize anew.
    @discardableResult
    package func submit(connectionID: UUID, roomID: RoomID, viewID: UUID, authors: [UserID]) -> Bool {
        guard roomID.uuidValue != nil, (1...128).contains(authors.count),
              authors.allSatisfy({ $0.uuidValue != nil }) else { return false }
        let authors = Array(Set(authors)).sorted { $0.rawValue < $1.rawValue }
        let accepted = state.value.withLock { state -> Bool in
            guard !state.closed else { state.rejected += 1; return false }
            if let index = state.queue.firstIndex(where: { $0.matches(connectionID: connectionID, roomID: roomID, viewID: viewID) }) {
                let old = state.queue[index]
                let merged = Array(Set(old.authors + authors)).sorted { $0.rawValue < $1.rawValue }
                let added = merged.count - old.authors.count
                guard merged.count <= 128, state.keys + added <= configuration.maximumKeys,
                      state.bytes + added * 64 <= configuration.maximumChargedBytes else {
                    state.rejected += 1; return false
                }
                state.queue[index].authors = merged
                state.keys += added; state.bytes += added * 64
                return true // Keep the original deadline; merging never renews it.
            }
            let offer = Offer(connectionID: connectionID, viewID: viewID, roomID: roomID,
                authors: authors, deadline: .now + configuration.lifetime)
            guard state.queue.count + state.changes.count + state.roomResets.count + (state.active ? 1 : 0) < configuration.maximumOffers,
                  state.keys + authors.count <= configuration.maximumKeys,
                  state.bytes + offer.charge <= configuration.maximumChargedBytes else {
                state.rejected += 1; return false
            }
            state.queue.append(offer); state.keys += authors.count; state.bytes += offer.charge
            return true
        }
        if accepted { signal.yield(()) }
        return accepted
    }

    /// One observation per committed room event, before per-recipient fanout.
    /// Overflow records a fixed-size reset obligation instead of losing an
    /// invalidation. Queue entries carry only bounded room/author identities.
    @discardableResult
    package func submitNicknameChange(_ change: AuthorGroupNicknameChange) -> Bool {
        let accepted = state.value.withLock { state -> Bool in
            guard !state.closed else { state.rejected += 1; return false }
            if let index = state.changes.firstIndex(where: { $0.roomID == change.roomID && $0.userID == change.userID }) {
                if state.changes[index].revision < change.revision { state.changes[index] = change }
                return true
            }
            guard state.queue.count + state.changes.count + state.roomResets.count + (state.active ? 1 : 0) < configuration.maximumOffers,
                  state.keys < configuration.maximumKeys, state.bytes <= configuration.maximumChargedBytes - 192 else {
                state.rejected += 1; state.resetPending = true; return false
            }
            state.changes.append(change); state.keys += 1; state.bytes += 192
            return true
        }
        signal.yield(())
        return accepted
    }

    /// A committed control, repaired baseline or data gap revokes local hints
    /// for this room. It does not carry an authorization decision.
    @discardableResult
    package func submitRoomReset(_ roomID: RoomID) -> Bool {
        guard roomID.uuidValue != nil else { return false }
        let accepted = state.value.withLock { state -> Bool in
            guard !state.closed else { state.rejected += 1; return false }
            if state.roomResets.contains(roomID) { return true }
            guard state.queue.count + state.changes.count + state.roomResets.count + (state.active ? 1 : 0) < configuration.maximumOffers,
                  state.keys < configuration.maximumKeys, state.bytes <= configuration.maximumChargedBytes - 192 else {
                state.rejected += 1; state.resetPending = true; return false
            }
            state.roomResets.insert(roomID); state.keys += 1; state.bytes += 192
            return true
        }
        signal.yield(())
        return accepted
    }

    public func statistics() -> Statistics {
        state.value.withLock { .init(pendingOffers: $0.queue.count, retainedKeys: $0.keys, chargedBytes: $0.bytes,
            activeConsumers: $0.active ? 1 : 0, rejected: $0.rejected, expired: $0.expired,
            pendingChanges: $0.changes.count, pendingRoomResets: $0.roomResets.count, resetPending: $0.resetPending, closed: $0.closed) }
    }

    public func close() async {
        state.value.withLock {
            $0.closed = true
            for offer in $0.queue { $0.keys -= offer.authors.count; $0.bytes -= offer.charge }
            $0.queue.removeAll()
            $0.keys -= $0.changes.count; $0.bytes -= $0.changes.count * 192
            $0.changes.removeAll(); $0.resetPending = false
            $0.keys -= $0.roomResets.count; $0.bytes -= $0.roomResets.count * 192; $0.roomResets.removeAll()
        }
        signal.finish(); worker.cancel()
        await worker.value
    }
}

/// Decode once per authorized body event/batch, and only when the ingress is
/// installed. The hint contains no display fields, token or cached permission.
package struct AuthorPresentationHints: Sendable {
    package let roomID: RoomID
    package let authors: [UserID]

    package init?(events: [DirectRoomLiveEvent]) {
        guard events.first?.groupMembershipRevision != nil else { return nil }
        self.init(validatedEvents: events, decodedPayloads: nil)
    }

    package init?(events: [DirectRoomLiveEvent], decodedPayloads: [IMRoomEventPayload]) {
        guard events.count == decodedPayloads.count,
              events.first?.groupMembershipRevision != nil else { return nil }
        self.init(validatedEvents: events, decodedPayloads: decodedPayloads)
    }

    package init?(directEvent: DirectRoomLiveEvent) {
        guard directEvent.groupMembershipRevision == nil, !directEvent.recipientUserIDs.isEmpty else { return nil }
        self.init(validatedEvents: [directEvent], decodedPayloads: nil)
    }

    package init?(directEvent: DirectRoomLiveEvent, decodedPayload: IMRoomEventPayload) {
        guard directEvent.groupMembershipRevision == nil, !directEvent.recipientUserIDs.isEmpty else { return nil }
        self.init(validatedEvents: [directEvent], decodedPayloads: [decodedPayload])
    }

    private init?(validatedEvents events: [DirectRoomLiveEvent], decodedPayloads: [IMRoomEventPayload]?) {
        guard let first = events.first else { return nil }
        var authors = Set<UserID>(), examinedBytes = 0
        for index in events.indices.prefix(128) {
            let event = events[index]
            guard event.roomID == first.roomID, event.groupMembershipRevision == first.groupMembershipRevision else { return nil }
            guard event.projectionKind == "message" else { continue }
            guard event.payload.count <= 65_536 - examinedBytes else { break }
            examinedBytes += event.payload.count
            let resolvedAuthor: UserID?
            if let cachedSender = event.senderUserID {
                resolvedAuthor = cachedSender
            } else if let decodedPayloads {
                resolvedAuthor = Self.author(in: decodedPayloads[index], roomID: first.roomID, sequence: event.roomSequence)
            } else {
                resolvedAuthor = Self.author(in: event.payload, roomID: first.roomID, sequence: event.roomSequence)
            }
            guard let user = resolvedAuthor else {
                continue
            }
            authors.insert(user)
        }
        guard !authors.isEmpty else { return nil }
        roomID = first.roomID; self.authors = authors.sorted { $0.rawValue < $1.rawValue }
    }

    /// Only invoked after the authorized page has crossed its response writer.
    /// Keep a small first-page sample; the server does not know visible rows.
    package init?(page: AuthorPresentationPageSample) {
        var authors = Set<UserID>(), ordered: [UserID] = []
        for entry in page.events {
            guard let user = Self.author(in: entry.payload, roomID: page.roomID, sequence: entry.roomSequence) else {
                continue
            }
            if authors.insert(user).inserted { ordered.append(user) }
            if ordered.count == AuthorPresentationPageSample.maximumAuthors { break }
        }
        guard !ordered.isEmpty else { return nil }
        roomID = page.roomID; self.authors = ordered
    }

    private static func author(in data: Data, roomID: RoomID, sequence: UInt64) -> UserID? {
        guard let payload = try? IMRoomEventPayload(serializedBytes: data) else { return nil }
        return author(in: payload, roomID: roomID, sequence: sequence)
    }

    private static func author(in payload: IMRoomEventPayload, roomID: RoomID, sequence: UInt64) -> UserID? {
        switch payload.kind {
        case .messageAccepted(let accepted)?:
            guard accepted.roomSequence == sequence,
                  (try? RoomID(wireBytes: accepted.roomID)) == roomID
            else { return nil }
            return try? UserID(wireBytes: accepted.senderUserID)
        case .messageEdited(let edited)?:
            guard edited.roomSequence == sequence,
                  (try? RoomID(wireBytes: edited.roomID)) == roomID,
                  let replacement = try? MessageEditReplacement.decode(from: edited),
                  replacement.state.senderUserID.uuidValue != nil
            else { return nil }
            return replacement.state.senderUserID
        default:
            return nil
        }
    }
}
