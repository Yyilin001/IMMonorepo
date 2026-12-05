import Foundation
import IMCore

// Fixed layout plus conservative string/data/collection allocation costs.
// Keep these explicit hot-model costs in step with their stored fields.
private typealias Cost = ActorPayloadBudget
extension RoomActivationToken: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        Cost.sum(192, Cost.textBytes(roomID.rawValue), Cost.textBytes(owner.shardID), Cost.textBytes(host.hostID.rawValue))
    }
}
extension RoomSubscriptionFence: ActorBudgetedPayload {
    package var actorRetainedBytes: Int { Cost.sum(96, activation.actorRetainedBytes) }
}
extension GatewayRealtimeDescriptor: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        Cost.sum(192, Cost.textBytes(identity.nodeID), Cost.textBytes(identity.serviceID),
            Cost.textBytes(address), Cost.dataBytes(endpointReference))
    }
}
extension ActorRoomLogPullWire: ActorBudgetedPayload {
    package var actorRetainedBytes: Int { Cost.sum(128, Cost.textBytes(roomID.rawValue), Cost.textBytes(actorUserID.rawValue)) }
}
extension RoomRequest: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        switch self {
        case .messaging(.sendOperation(let command)): Cost.sum(64, command.estimatedRetainedBytes)
        case .roomLog(.pull(let command)): Cost.sum(64, command.actorRetainedBytes)
        case .mediaAuthorization(.profileVisibilityBatch(let request)): Cost.sum(64, request.actorRetainedBytes)
        case .mediaAuthorization(.profileVisibilityCohort(let request)): Cost.sum(64, request.actorRetainedBytes)
        default: Cost.reflectedBytes(of: self)
        }
    }
}
extension ActorProfileVisibilityBatchWire: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        // Includes both identifiers' inline String/UUID caches, room kind and
        // the target array. Each target separately charges inline storage and text.
        var cost = Cost.sum(160, Cost.textBytes(roomID.rawValue), Cost.textBytes(actorUserID.rawValue))
        for target in targetUserIDs { cost = Cost.sum(cost, 64, Cost.textBytes(target.rawValue)) }
        return cost
    }
}
extension ActorProfileVisibilityCohortWire: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        requests.reduce(Cost.sum(192, Cost.textBytes(roomID.rawValue))) { Cost.sum($0, $1.actorRetainedBytes) }
    }
}
extension ActorGroupMemberPresentationWire: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        Cost.sum(192, Cost.textBytes(roomID.rawValue), Cost.textBytes(userID.rawValue), groupNickname.map(Cost.textBytes) ?? 0)
    }
}
extension ActorProfileVisibilityBatchSnapshotWire: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        // Charge all retained values even for malformed/oversized responses.
        // Never serialize or traverse a reflective value tree for admission.
        var cost = Cost.sum(320, request.actorRetainedBytes, activation.actorRetainedBytes)
        for user in visibleTargetUserIDs { cost = Cost.sum(cost, 64, Cost.textBytes(user.rawValue)) }
        for member in groupMembers { cost = Cost.sum(cost, member.actorRetainedBytes) }
        return cost
    }
}
extension OperationIdentity: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        var cost = Cost.sum(128, Cost.textBytes(accountID.rawValue), Cost.textBytes(operation.rawOperationID))
        switch scope {
        case .account(let user): cost = Cost.sum(cost, Cost.textBytes(user.rawValue))
        case .room(let room): cost = Cost.sum(cost, Cost.textBytes(room.rawValue))
        case .userPair(let a, let b): cost = Cost.sum(cost, Cost.textBytes(a.rawValue), Cost.textBytes(b.rawValue))
        case .message(let room, let message): cost = Cost.sum(cost, Cost.textBytes(room.rawValue), Cost.textBytes(message.rawValue))
        case .device(let user, let device): cost = Cost.sum(cost, Cost.textBytes(user.rawValue), Cost.textBytes(device.rawValue))
        }
        return cost
    }
}
extension MessageSendOperationReceipt: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        let acceptance: Int
        switch outcome {
        case .accepted(let result): acceptance = Cost.sum(64, Cost.textBytes(result.messageID.rawValue))
        case .rejected: acceptance = 64
        }
        return Cost.sum(128, identity.actorRetainedBytes, Cost.dataBytes(fingerprint.digest), acceptance)
    }
}
extension MessageSendOperationRecoveryResult: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        switch self {
        case .receipt(let receipt): Cost.sum(32, receipt.actorRetainedBytes)
        case .deferred(let hint): Cost.sum(128, hint.identity.actorRetainedBytes, Cost.dataBytes(hint.fingerprint.digest))
        case .unresolved, .fingerprintConflict: 128
        }
    }
}
extension RoomResponse: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        switch self {
        case .messaging(.sendOperation(let result)): Cost.sum(64, result.actorRetainedBytes)
        case .roomLog(.page(let page)): Cost.sum(64, page.actorRetainedBytes)
        case .mediaAuthorization(.profilesVisible(let value)): Cost.sum(64, value.actorRetainedBytes)
        case .mediaAuthorization(.profilesVisibleCohort(let values)):
            values.reduce(128) { Cost.sum($0, $1.actorRetainedBytes) }
        default: Cost.reflectedBytes(of: self)
        }
    }
}
extension RealtimeRoomEvent: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        var cost = Cost.sum(256, Cost.textBytes(roomID.rawValue), Cost.textBytes(sourceEventID.rawValue),
            Cost.textBytes(projectionKind), Cost.dataBytes(payload))
        for user in recipientUserIDs { cost = Cost.sum(cost, 64, Cost.textBytes(user.rawValue)) }
        return cost
    }
}
private func memberCost(_ members: [RoomSubscriptionMember]) -> Int {
    members.reduce(64) { Cost.sum($0, 32, Cost.textBytes($1.userID.rawValue)) }
}
extension RoomSubscriptionDelivery: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        let body: Int
        switch payload {
        case .baseline(let members), .baselinePage(_, _, let members): body = Cost.sum(64, memberCost(members))
        case .grant(let member, _): body = Cost.sum(64, Cost.textBytes(member.userID.rawValue))
        case .broadcast(let event): body = event.actorRetainedBytes
        case .event(let event, let members): body = Cost.sum(event.actorRetainedBytes, memberCost(members))
        case .head, .authorizationInvalidated: body = 64
        case .revoke(let user, _): body = Cost.sum(64, Cost.textBytes(user.rawValue))
        }
        return Cost.sum(128, fence.actorRetainedBytes, body)
    }
}
extension RoomSubscriptionDeliveryBatch: ActorBudgetedPayload {
    package var actorRetainedBytes: Int { deliveries.reduce(64) { Cost.sum($0, $1.actorRetainedBytes) } }
}
extension ActorRoomLogPageWire: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        events.reduce(Cost.sum(192, Cost.textBytes(roomID.rawValue))) {
            Cost.sum($0, 128, Cost.textBytes($1.sourceEventID.rawValue), Cost.textBytes($1.projectionKind), Cost.dataBytes($1.payload))
        }
    }
}
