import IMServerInfrastructure
import IMServerApplication
import IMServerContracts

extension OwnerAwareForwardPlanPort {
    public init(router:any RoomShardRouting,rooms:RoomRefForwardPort) {
        self.init(router:router,execute:{try await rooms.execute($0,deadline:$1)})
    }
}
