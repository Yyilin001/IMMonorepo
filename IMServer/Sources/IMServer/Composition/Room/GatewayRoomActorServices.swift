import IMServerInfrastructure
import IMServerApplication
import IMServerContracts
import Foundation
import IMActorContracts
import IMActorRuntime

/// 面向网关的现有房间能力组合。所有成员共用固定 Core 端点和有限的调用预算；
/// 创建操作交由独立的控制域协调者处理，因为此时房间尚不存在。
public struct GatewayRoomActorServices: Sendable {
    let messaging: RoomRefMessagingClient
    public let administration: RoomRefAdministrationClient
    let queries: RoomRefQueryClient
    let receipts: RoomRefReadReceiptClient
    let eventLog: RoomRefGroupEventLogClient

    public init(directory: RoomCoreCommands, callTimeout: ActorMilliseconds,
                readReceiptControlStore: any ReadReceiptControlStore,
                databaseWorkAdmission: DatabaseWorkAdmissionController? = nil,
                maximumConcurrentRecoveryRooms: Int = 8,
                now: @escaping @Sendable () -> Date = Date.init) {
        messaging = .init(directory: directory, callTimeout: callTimeout)
        administration = .init(directory: directory, callTimeout: callTimeout.duration)
        let queries = RoomRefQueryClient(directory: directory,
            callTimeout: callTimeout.duration,
            maximumConcurrentRooms: maximumConcurrentRecoveryRooms)
        self.queries = queries
        receipts = .init(rooms: queries, control: readReceiptControlStore,
            databaseWorkAdmission: databaseWorkAdmission, now: now)
        eventLog = .init(rooms: queries)
    }
}
