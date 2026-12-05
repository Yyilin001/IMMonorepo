import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

extension ActorGroupCreationIntentWire {
    public init(domain: GroupRoomCreationIntent) {
        self.init(actorUserID: domain.actorUserID, operationID: domain.operationID, roomID: domain.roomID,
                  eventID: domain.eventID, roomShardID: domain.roomShardID, routeEpoch: domain.routeEpoch,
                  requestFingerprint: domain.requestFingerprint, audienceMemberCount: domain.audienceMemberCount,
                  state: domain.state == .prepared ? .prepared : .committed)
    }
    public func toDomain() throws -> GroupRoomCreationIntent {
        guard roomShardID == roomShardID.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw GroupRoomCreationIntentStoreError.invalidIntent
        }
        return try .init(actorUserID: actorUserID, operationID: operationID, roomID: roomID, eventID: eventID,
                  roomShardID: roomShardID, routeEpoch: routeEpoch, requestFingerprint: requestFingerprint,
                  audienceMemberCount: audienceMemberCount,
                  state: state == .prepared ? .prepared : .committed)
    }
}

extension ActorGroupCreationManifestPageWire {
    public init(domain: GroupRoomCreationManifestPage) {
        self.init(pageNumber: domain.pageNumber, memberUserIDs: domain.memberUserIDs,
                  isFinal: domain.isFinal, digest: domain.digest)
    }
    public func toDomain() throws -> GroupRoomCreationManifestPage {
        let page = try GroupRoomCreationManifestPage(pageNumber: pageNumber, memberUserIDs: memberUserIDs, isFinal: isFinal)
        guard page.memberUserIDs == memberUserIDs, page.digest == digest else {
            throw GroupRoomCreationIntentStoreError.invalidIntent
        }
        return page
    }
}
