import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore

public typealias AvatarImportAuthorization = @Sendable (ProfileViewLookupKey,MediaID,ResourceVariantID,UserID,DeviceID) async throws -> Void
public struct ResourceImportSourceAccess:Sendable {
    let database:any Database
    let recheck:@Sendable () async throws -> Void
}
public struct ResourceImportSourceResolver:Sendable {
    let control:any Database
    let rooms:any RoomShardRouting
    let owners:[String:any Database]
    let authorization:ActorRoomMediaAuthorizationPort
    let avatarAuthorization:AvatarImportAuthorization
    public init(controlDatabase:any Database,rooms:any RoomShardRouting,ownerDatabases:[String:any Database],
                authorization:ActorRoomMediaAuthorizationPort,avatarAuthorization:@escaping AvatarImportAuthorization) {
        control=controlDatabase;self.rooms=rooms;owners=ownerDatabases;self.authorization=authorization;self.avatarAuthorization=avatarAuthorization
    }
    func database(for source:ResourceImportSource) async throws -> any Database {
        switch source {
        case .avatar:return control
        case .message(let location,_,_):
            let route=try await rooms.route(for:location.roomID)
            guard let owner=owners[route.shardID] else { throw ResourceProviderError.configurationInvalid }
            return owner
        }
    }
    func authorize(_ source:ResourceImportSource,actor:UserID,device:DeviceID) async throws -> ResourceImportSourceAccess {
        switch source {
        case .avatar(let key,let mediaID,let variantID):
            try await avatarAuthorization(key,mediaID,variantID,actor,device)
            return .init(database:control,recheck:{try await avatarAuthorization(key,mediaID,variantID,actor,device)})
        case .message(let location,let mediaID,_):
            let route=try await rooms.route(for:location.roomID)
            guard let owner=owners[route.shardID],let snapshot=try await authorization.capture(
                .init(roomID:location.roomID,messageID:location.messageID,mediaID:mediaID,actorUserID:actor),deadline:.now + .seconds(10))
            else { throw MediaStoreError.downloadNotAuthorized }
            return .init(database:owner,recheck:{
                guard try await rooms.route(for:location.roomID)==route,
                      try await authorization.recheck(snapshot,actorUserID:actor,deadline:.now + .seconds(10)) else { throw MediaStoreError.downloadNotAuthorized }
            })
        }
    }
}
