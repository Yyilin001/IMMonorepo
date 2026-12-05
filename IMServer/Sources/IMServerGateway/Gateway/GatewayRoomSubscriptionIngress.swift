import Foundation
import Synchronization
import IMCore
import IMActorContracts
import IMServerContracts

/// Authenticated Actor ingress for room-local subscriptions. Composition installs
/// source ownership and a delivery session; packets cannot grant either.
/// Control results wait for connection EventLoop projections. Callbacks offer
/// bounded work carrying immutable permits for the final socket-local check.
public final class GatewayRoomSubscriptionIngress: RoomSubscriptionHandler, Sendable {
    public typealias OfferEvent = @Sendable (RealtimeRoomEvent, [GatewayRoomSubscriptionAuthority.Permit]) -> Void
    public typealias OfferBroadcasts = @Sendable ([RealtimeRoomEvent], [GatewayRoomSubscriptionAuthority.Permit]) -> Void
    public typealias OfferHead = @Sendable (RoomID, UInt64) -> Void
    public let authority: GatewayRoomSubscriptionAuthority
    private let offerEvent: OfferEvent
    private let offerBroadcasts: OfferBroadcasts?
    private let offerHead: OfferHead
    private let observePresentationEvent: @Sendable (RealtimeRoomEvent) -> Void
    private let invalidatePresentations: @Sendable (RoomID) -> Void

    public init(authority: GatewayRoomSubscriptionAuthority, maximumRooms: Int = 256,
                offerEvent: @escaping OfferEvent, offerHead: @escaping OfferHead,
                offerBroadcasts: OfferBroadcasts? = nil,
                observePresentationEvent: @escaping @Sendable (RealtimeRoomEvent) -> Void = { _ in },
                invalidatePresentations: @escaping @Sendable (RoomID) -> Void = { _ in }) {
        precondition(maximumRooms > 0)
        self.authority = authority
        self.offerEvent = offerEvent; self.offerHead = offerHead
        self.offerBroadcasts = offerBroadcasts
        self.observePresentationEvent = observePresentationEvent; self.invalidatePresentations = invalidatePresentations
    }

    @discardableResult
    public func install(fence: RoomSubscriptionFence, sourceShardID: String,
                        serviceID: String, session: RoomDeliverySession,
                        afterAuthoritativeReset: Bool = false) async -> Bool {
        guard sourceShardID == fence.activation.owner.shardID,
              !sourceShardID.isEmpty, sourceShardID.utf8.count <= 128 else { return false }
        let installed = await authority.install(fence: fence, serviceID: serviceID, session: session,
            afterAuthoritativeReset: afterAuthoritativeReset)
        if installed {
            let obsolete = authority.releaseSupersededHostSessions(confirmed: session, serviceID: serviceID)
            if !obsolete.isEmpty {
                let notify = sessionChanged.withLock { $0 }
                for host in obsolete { await notify?(host) }
            }
        }
        return installed
    }

    @discardableResult
    public func retire(fence: RoomSubscriptionFence) async -> Bool { await authority.retire(fence: fence) }

    /// A successful local repair can outlive its original head publication.
    /// This advisory wake grants no authority; the consumer captures fresh gates.
    package func resignalProgress(roomID: RoomID) async {
        if let head = await authority.recoveryHighWatermark(roomID: roomID) { offerHead(roomID, head) }
    }

    private let sessionChanged = Synchronization.Mutex<(@Sendable (ActorHostIdentity) async -> Void)?>(nil)
    public func configureSessionChanged(_ notify: @escaping @Sendable (ActorHostIdentity) async -> Void) {
        sessionChanged.withLock { precondition($0 == nil); $0 = notify }
    }
    private let baselineRequired = Synchronization.Mutex<(@Sendable (RoomID) async -> Void)?>(nil)
    public func configureBaselineRequired(_ notify: @escaping @Sendable (RoomID) async -> Void) {
        baselineRequired.withLock { precondition($0 == nil); $0 = notify }
    }
    private func requestBaseline(for fence: RoomSubscriptionFence) async {
        guard await authority.requiresBaseline(fence: fence) else { return }
        let notify = baselineRequired.withLock { $0 }
        await notify?(fence.roomID)
    }
    public func applyDeliverySession(_ pulse: RoomDeliverySessionPulse,
        authenticatedServiceID: String) async -> RoomDeliverySessionResult {
        let result = authority.applyDeliverySession(pulse, serviceID: authenticatedServiceID)
        if result != .stale {
            let notify = sessionChanged.withLock { $0 }
            await notify?(pulse.session.host)
        }
        return result
    }
    public func applyRoomSubscription(_ delivery: RoomSubscriptionDelivery,
                                      authenticatedServiceID: String, sourceShardID: String) async -> RoomSubscriptionDeliveryResult {
        let (result, permits) = await admit(delivery, authenticatedServiceID: authenticatedServiceID,
            sourceShardID: sourceShardID)
        if case .appliedThrough = result {
            offerBody(delivery.payload, permits: permits)
            await resignalProgress(roomID: delivery.fence.roomID)
        }
        return result
    }

    private func offerBody(_ payload: RoomSubscriptionPayload, permits: [GatewayRoomSubscriptionAuthority.Permit]) {
        guard !permits.isEmpty else { return }
        switch payload {
        case .event(let event, _), .broadcast(let event): offerEvent(event, permits)
        default: break
        }
    }

    private func admit(_ delivery: RoomSubscriptionDelivery, authenticatedServiceID: String,
        sourceShardID: String) async -> (RoomSubscriptionDeliveryResult, [GatewayRoomSubscriptionAuthority.Permit]) {
        guard sourceShardID == delivery.fence.activation.owner.shardID else { return (.stale, []) }
        switch await authority.apply(delivery, authenticatedServiceID: authenticatedServiceID,
            observeAccepted: { [observePresentationEvent, invalidatePresentations] accepted in
                switch accepted.payload {
                case .event(let event, _), .broadcast(let event): observePresentationEvent(event)
                case .baseline, .grant, .revoke, .authorizationInvalidated, .head:
                    invalidatePresentations(accepted.fence.roomID)
                case .baselinePage(let index, let total, _):
                    if (index + 1) * RoomSubscriptionPayload.maximumBaselinePageMembers >= total {
                        invalidatePresentations(accepted.fence.roomID)
                    }
                }
            }) {
        case .applied(let permits):
            return (.appliedThrough(delivery.deliverySequence), permits)
        case .snapshotRequired:
            invalidatePresentations(delivery.fence.roomID)
            await requestBaseline(for: delivery.fence)
            return (.snapshotRequired, [])
        case .stale, .invalid:
            await requestBaseline(for: delivery.fence)
            return (.stale, [])
        }
    }
    public func applyRoomSubscriptionBatch(_ batch: RoomSubscriptionDeliveryBatch,
        authenticatedServiceID: String, sourceShardID: String) async -> RoomSubscriptionBatchResult {
        do {
            return await applyRoomSubscriptionBatch(try batch.validated(),
                authenticatedServiceID: authenticatedServiceID, sourceShardID: sourceShardID)
        } catch {
            return .init(receipts: Array(Set(batch.deliveries.map(\.fence))).map { .init(fence: $0, result: .stale) })
        }
    }

    public func applyRoomSubscriptionBatch(_ batch: ValidatedRoomSubscriptionBatch,
        authenticatedServiceID: String, sourceShardID: String) async -> RoomSubscriptionBatchResult {
        if BenchmarkDeliveryTrace.enabled {
            for item in batch.batch.deliveries where BenchmarkDeliveryTrace.samples(item.fence.roomID.rawValue) {
                switch item.payload {
                case .broadcast(let e), .event(let e, _):
                    BenchmarkDeliveryTrace.record("gateway", e.roomID.rawValue, e.roomSequence, item.fence.subscriptionID.uuidString)
                default: break
                }
            }
        }
        // A single room needs no child task; multi-room controls stay concurrent.
        if batch.rooms.count == 1 {
            return .init(receipts: [await applyRoom(batch.rooms[0], in: batch,
                authenticatedServiceID: authenticatedServiceID, sourceShardID: sourceShardID)])
        }
        return await withTaskGroup(of: (Int, RoomSubscriptionBatchReceipt).self) { group in
            for (index, room) in batch.rooms.enumerated() {
                group.addTask {
                    (index, await self.applyRoom(room, in: batch,
                        authenticatedServiceID: authenticatedServiceID, sourceShardID: sourceShardID))
                }
            }
            var receipts = [RoomSubscriptionBatchReceipt?](repeating: nil, count: batch.rooms.count)
            for await (index, receipt) in group { receipts[index] = receipt }
            return .init(receipts: receipts.map { $0! })
        }
    }

    private func applyRoom(_ room: ValidatedRoomSubscriptionBatch.Room, in batch: ValidatedRoomSubscriptionBatch,
        authenticatedServiceID: String, sourceShardID: String) async -> RoomSubscriptionBatchReceipt {
        var result: RoomSubscriptionDeliveryResult = .stale
        var accepted = false
        var broadcasts: [RealtimeRoomEvent] = []
        var audience: [GatewayRoomSubscriptionAuthority.Permit] = []

        func flushBroadcasts() {
            if broadcasts.count == 1, let event = broadcasts.first { offerEvent(event, audience) }
            else if !broadcasts.isEmpty { offerBroadcasts?(broadcasts, audience) }
            broadcasts.removeAll(keepingCapacity: true)
        }

        for index in room.indices {
            let delivery = batch.batch.deliveries[index]
            let broadcast: RealtimeRoomEvent?
            if offerBroadcasts != nil, case .broadcast(let event) = delivery.payload, event.excludedConnectionID == nil {
                broadcast = event
            } else {
                flushBroadcasts()
                broadcast = nil
            }
            let (admission, permits) = await admit(delivery,
                authenticatedServiceID: authenticatedServiceID, sourceShardID: sourceShardID)
            result = admission
            guard case .appliedThrough = result else { break }
            accepted = true
            if let broadcast, !permits.isEmpty {
                // A grant or a connection can change while awaiting authority.
                // Share a frame only across equal permits for every body in it.
                if let first = broadcasts.first,
                   first.groupMembershipRevision != broadcast.groupMembershipRevision || audience != permits {
                    flushBroadcasts()
                }
                audience = permits
                broadcasts.append(broadcast)
            } else {
                flushBroadcasts()
                offerBody(delivery.payload, permits: permits)
            }
        }
        flushBroadcasts()
        // The latest retained head covers the entire applied prefix, even if
        // the batch stops at a later rejected entry.
        if accepted { await resignalProgress(roomID: room.fence.roomID) }
        return .init(fence: room.fence, result: result)
    }
}
