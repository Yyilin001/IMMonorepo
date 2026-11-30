/// The service configuration binds all stores to the same canonical database.
public enum V2FixedShardSources {
    public static func requireSingleStore(primaryURL: String, rooms: [V2RoomShardStorageConfiguration],
                                          users: [V2UserShardStorageConfiguration]? = nil) throws {
        guard rooms.count == 1, rooms.allSatisfy({ $0.databaseURL == primaryURL && $0.schema == "im_v2" }),
              users.map({ $0.count == 1 && $0.allSatisfy { $0.databaseURL == primaryURL && $0.schema == "im_v2" } }) != false else {
            throw V2UserShardRouterError.invalidRoute
        }
    }
}
