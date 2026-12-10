import Foundation
import IMCore

/// The connection owns one foreground view and one bounded, disposable inbox.
/// Queued values keep their original monotonic deadlines; dequeue never renews
/// authority. A consumer must recheck those deadlines before display/download.
struct AuthorPresentationInbox: Sendable {
    static let maximumFrames = 8
    static let maximumBytes = 64 * 1_024
    let streamID: UUID
    let actorUserID: UserID
    let deviceID: DeviceID
    private var receiver: AuthorPresentationReceivingState
    private(set) var view: AuthorPresentationView?
    private var subscribed = false
    private var queue: [(value: ReceivedAuthorPresentationDelta, bytes: Int)] = []
    private(set) var queuedBytes = 0

    init(streamID: UUID, actorUserID: UserID, deviceID: DeviceID) {
        self.streamID = streamID; self.actorUserID = actorUserID; self.deviceID = deviceID
        receiver = .init(actorUserID: actorUserID, deviceID: deviceID)
    }

    mutating func begin(messageRoomIDs: [RoomID]) throws -> AuthorPresentationView {
        let next = try receiver.beginView(streamID: streamID, messageRoomIDs: messageRoomIDs)
        view = next; subscribed = false; clearQueue()
        return next
    }

    mutating func end(_ ending: AuthorPresentationView) {
        guard view == ending else { return }
        receiver.endView(ending); view = nil; subscribed = false; clearQueue()
    }

    /// Capture the exact local view at request registration, before any socket
    /// suspension. Arbitrary callers cannot supply a nonce with no causal start.
    func requestedView(_ request: IMAuthorPresentationStart) throws -> AuthorPresentationView {
        guard let view, view.renewBy > .now,
              let decoded = try? AuthorPresentationWireCodec.decode(start: request),
              decoded.streamID == view.streamID,
              decoded.viewID == view.viewID,
              decoded.messageRoomIDs == view.messageRoomIDs else {
            throw TLSFrameConnectionError.unexpectedResponse
        }
        return view
    }

    mutating func confirm(_ requested: AuthorPresentationView, response: IMAuthorPresentationStart) throws {
        guard let decoded = try? AuthorPresentationWireCodec.decode(start: response),
              decoded.streamID == requested.streamID,
              decoded.viewID == requested.viewID,
              decoded.messageRoomIDs == requested.messageRoomIDs else {
            throw TLSFrameConnectionError.unexpectedResponse
        }
        // An older response is correlated but cannot reactivate a departed page.
        guard view == requested, requested.renewBy > .now else { return }
        subscribed = true
    }

    mutating func accept(_ wire: IMAuthorPresentationDelta, byteCount: Int) throws {
        let decoded: AuthorPresentationDelta
        do {
            decoded = try AuthorPresentationWireCodec.decode(delta: wire)
        } catch {
            throw TLSFrameConnectionError.unexpectedResponse
        }
        try acceptDecoded(decoded, byteCount: byteCount)
    }

    mutating func accept(_ payload: Data) throws {
        let decoded = try AuthorPresentationDelta.decode(payload)
        try acceptDecoded(decoded, byteCount: payload.count)
    }

    private mutating func acceptDecoded(_ decoded: AuthorPresentationDelta, byteCount: Int) throws {
        guard decoded.streamID == streamID, decoded.actorUserID == actorUserID,
              decoded.deviceID == deviceID else { throw TLSFrameConnectionError.unexpectedResponse }
        guard subscribed, let view, decoded.viewID == view.viewID,
              let value = try receiver.receive(decoded, for: view, at: .now), !value.entries.isEmpty else { return }
        while !queue.isEmpty && (queue.count >= Self.maximumFrames || queuedBytes + byteCount > Self.maximumBytes) {
            queuedBytes -= queue.removeFirst().bytes
        }
        queue.append((value, byteCount)); queuedBytes += byteCount
    }

    mutating func next(for expected: AuthorPresentationView) throws -> ReceivedAuthorPresentationDelta? {
        guard view == expected, expected.renewBy > .now else { throw ProfilePresentationError.inactive }
        guard !queue.isEmpty else { return nil }
        let item = queue.removeFirst(); queuedBytes -= item.bytes
        return item.value
    }

    private mutating func clearQueue() { queue.removeAll(keepingCapacity: false); queuedBytes = 0 }
}

/// Only an explicitly opted-in foreground owner consumes supplements. The owner
/// renews the nonce before `renewBy` and ends it on privacy/lifecycle changes.
public protocol AuthorPresentationSource: Sendable {
    func beginAuthorPresentationView(messageRoomIDs: [RoomID]) async throws -> AuthorPresentationView
    /// Clears local delivery immediately. The page owner separately drains the
    /// matching remote `stopAuthorPresentation` on its original connection.
    func endAuthorPresentationView(_ view: AuthorPresentationView) async
    func nextAuthorPresentationDelta(for view: AuthorPresentationView) async throws -> ReceivedAuthorPresentationDelta
}

/// An optional supplement on a normally authorized room subscription. A nonce
/// never creates room access by itself and does not change the durable cursor.
public protocol ClientAuthorPresentationSubscriptionTransport: Sendable {
    func startAuthorPresentation(_ view: AuthorPresentationView) async throws
    /// Stops only this nonce on its original connection; preserves room events.
    func stopAuthorPresentation(_ view: AuthorPresentationView) async throws
    func acknowledgeAuthorPresentation(_ receipt: AuthorPresentationReceipt) async throws
    func replaceAuthorPresentationInterests(_ interests: AuthorPresentationInterests) async throws
}

extension ProtobufSyncTransport: ClientAuthorPresentationSubscriptionTransport {}
