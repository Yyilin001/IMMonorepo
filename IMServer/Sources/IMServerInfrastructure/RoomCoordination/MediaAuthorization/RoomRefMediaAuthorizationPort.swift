import IMServerApplication
import IMActorContracts
import IMActorRuntime

public extension ActorRoomMediaAuthorizationPort {
    init(directory: RoomCoreCommands) {
        self.init { query, deadline in
            let principal: RoomClientPrincipal
            switch query {
            case .profileVisibilityCohort(let cohort):
                guard cohort.validatedTargetCount != nil else { throw RoomCallFailure.notAccepted(.invalidRequest) }
                principal = .service
            default:
                guard let actor = query.actorUserID else { throw RoomCallFailure.notAccepted(.invalidRequest) }
                principal = .user(actor)
            }
            let response = try await directory.call(.mediaAuthorization(query),
                principal: principal, deadline: deadline)
            guard case .mediaAuthorization(let value) = response else { throw RoomCallFailure.outcomeUnknown }
            return value
        }
    }
}
