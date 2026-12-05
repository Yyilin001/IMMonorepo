import IMServerApplication
import FluentKit
import IMCore

extension ResourceProfilePresentationService {
    public init(controlDatabase: any Database, authorization: ActorRoomMediaAuthorizationPort,
                avatars: ResourceAvatarDelivery) {
        self.init(controlReads: ProfileControlBatcher(database: controlDatabase),
            avatars: { requests in try await avatars.authorizedAvatars(requests: requests, database: controlDatabase) },
            authorization: authorization)
    }
}
