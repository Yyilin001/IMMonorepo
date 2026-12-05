import IMActorContracts

private typealias Cost = ActorPayloadBudget
extension ActorAuthenticatedCall: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        let principalCost: Int
        switch principal { case .user(let user): principalCost = Cost.textBytes(user.rawValue); case .service: principalCost = 32 }
        return Cost.sum(384, Cost.textBytes(serviceID.rawValue), Cost.textBytes(recipient.hostID.rawValue),
            principalCost, request.actorRetainedBytes)
    }
}
extension ActorAuthenticatedReply: ActorBudgetedPayload {
    package var actorRetainedBytes: Int { Cost.sum(224, Cost.textBytes(host.hostID.rawValue), response.actorRetainedBytes) }
}
extension ActorRPCRequest: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        switch self {
        case .roomCommand(let request): Cost.sum(64, request.actorRetainedBytes)
        case .messageBatch(let items):
            items.reduce(64) { Cost.sum($0, $1.operation.estimatedRetainedBytes) }
        default: Cost.reflectedBytes(of: self)
        }
    }
}
extension ActorRPCResponse: ActorBudgetedPayload {
    package var actorRetainedBytes: Int {
        switch self {
        case .result(let response): Cost.sum(32, response.actorRetainedBytes)
        case .acknowledged: 64
        case .messageBatch(let items):
            items.reduce(64) { cost, item in
                switch item.outcome {
                case .result(let result): Cost.sum(cost, result.actorRetainedBytes)
                case .failure: Cost.sum(cost, 64)
                }
            }
        default: Cost.reflectedBytes(of: self)
        }
    }
}
