import Foundation
import IMCore

public struct RoomSubscriptionSubscribeCommand: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public let gatewayDescriptor: GatewayRealtimeDescriptor
    public init(roomID: RoomID, actorUserID: UserID, gatewayDescriptor: GatewayRealtimeDescriptor) {
        self.roomID = roomID; self.actorUserID = actorUserID; self.gatewayDescriptor = gatewayDescriptor
    }
}

public struct RoomSubscriptionActivateCommand: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public let gatewayDescriptor: GatewayRealtimeDescriptor
    public let fence: RoomSubscriptionFence
    public init(roomID: RoomID, actorUserID: UserID, gatewayDescriptor: GatewayRealtimeDescriptor,
                fence: RoomSubscriptionFence) {
        self.roomID = roomID; self.actorUserID = actorUserID; self.gatewayDescriptor = gatewayDescriptor
        self.fence = fence
    }
}

/// Explicitly rebuilds the entire Gateway/room shared subscription. The
/// expected fence prevents a late recovery request from replacing a newer cut.
public struct RoomSubscriptionResetCommand: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public let gatewayDescriptor: GatewayRealtimeDescriptor
    public let expectedFence: RoomSubscriptionFence
    /// Present when the Gateway retired the returned session locally. The
    /// Host must supersede only this exact generation, never a newer one.
    public let replacingDeliverySession: RoomDeliverySession?
    public init(roomID: RoomID, actorUserID: UserID, gatewayDescriptor: GatewayRealtimeDescriptor,
                expectedFence: RoomSubscriptionFence, replacingDeliverySession: RoomDeliverySession? = nil) {
        self.roomID = roomID; self.actorUserID = actorUserID; self.gatewayDescriptor = gatewayDescriptor
        self.expectedFence = expectedFence; self.replacingDeliverySession = replacingDeliverySession
    }
}

public struct RoomSubscriptionUnsubscribeCommand: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public let gatewayDescriptor: GatewayRealtimeDescriptor
    public let expectedFence: RoomSubscriptionFence
    public let memberRevision: UInt64
    public init(roomID: RoomID, actorUserID: UserID, gatewayDescriptor: GatewayRealtimeDescriptor,
                memberRevision: UInt64, expectedFence: RoomSubscriptionFence) {
        self.expectedFence = expectedFence
        self.roomID = roomID; self.actorUserID = actorUserID; self.gatewayDescriptor = gatewayDescriptor
        self.memberRevision = memberRevision
    }
}

public enum RoomSubscriptionCommand: Codable, Equatable, Sendable {
    case subscribe(RoomSubscriptionSubscribeCommand)
    case activate(RoomSubscriptionActivateCommand)
    case reset(RoomSubscriptionResetCommand)
    case unsubscribe(RoomSubscriptionUnsubscribeCommand)
    public var roomID: RoomID {
        switch self { case .subscribe(let value): value.roomID; case .activate(let value): value.roomID; case .reset(let value): value.roomID; case .unsubscribe(let value): value.roomID }
    }
    public var actorUserID: UserID {
        switch self { case .subscribe(let value): value.actorUserID; case .activate(let value): value.actorUserID; case .reset(let value): value.actorUserID; case .unsubscribe(let value): value.actorUserID }
    }
    public var gatewayDescriptor: GatewayRealtimeDescriptor {
        switch self { case .subscribe(let value): value.gatewayDescriptor; case .activate(let value): value.gatewayDescriptor; case .reset(let value): value.gatewayDescriptor; case .unsubscribe(let value): value.gatewayDescriptor }
    }
    public func validate() throws {
        try gatewayDescriptor.validate()
        guard roomID.uuidValue != nil, actorUserID.uuidValue != nil else {
            throw ActorContractError.invalidConfiguration("room subscription identifiers")
        }

        if case .unsubscribe(let value) = self {
            try value.expectedFence.validate()
            guard value.expectedFence.roomID == roomID else { throw ActorContractError.invalidConfiguration("subscription cleanup fence") }
        }
        if case .activate(let value) = self {
            guard value.fence.roomID == roomID, value.fence.generation > 0,
                  value.fence.baselineSequence <= UInt64(Int64.max) else {
                throw ActorContractError.invalidConfiguration("room subscription activation")
            }
        }
        if case .reset(let value) = self {
            guard value.expectedFence.roomID == roomID, value.expectedFence.generation > 0,
                  value.expectedFence.baselineSequence <= UInt64(Int64.max) else {
                throw ActorContractError.invalidConfiguration("room subscription reset fence")
            }
            if let session = value.replacingDeliverySession {
                try session.validate()
                guard session.host == value.expectedFence.activation.host,
                      session.gateway == gatewayDescriptor.identity else {
                    throw ActorContractError.invalidConfiguration("room subscription reset session")
                }
            }
        }
        if case .unsubscribe(let value) = self,
           value.memberRevision > UInt64(Int64.max) {
            throw ActorContractError.invalidConfiguration("room subscription member revision")
        }
    }
}

/// Authorization is bound to an authenticated delivery-session generation.
public struct RoomSubscriptionGrant: Codable, Equatable, Sendable {
    public let fence: RoomSubscriptionFence
    public let memberRevision: UInt64
    public let userBaselineSequence: UInt64
    public let deliverySession: RoomDeliverySession
    public init(fence: RoomSubscriptionFence, memberRevision: UInt64,
                userBaselineSequence: UInt64, deliverySession: RoomDeliverySession) {
        self.fence = fence; self.memberRevision = memberRevision
        self.userBaselineSequence = userBaselineSequence; self.deliverySession = deliverySession
    }
}

public enum RoomSubscriptionFailure: String, Codable, Equatable, Sendable {
    case unauthorized, stale, overloaded, unavailable, invalidRequest
}

public enum RoomSubscriptionResult: Codable, Equatable, Sendable {
    case granted(RoomSubscriptionGrant)
    case activated
    case unsubscribed
    case failure(RoomSubscriptionFailure)
}
