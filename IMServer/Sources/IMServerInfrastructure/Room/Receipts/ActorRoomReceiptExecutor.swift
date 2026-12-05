import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore

/// 房间侧回执适配器。物理 RoomActor 轮次只能调用
/// 受激活围栏保护的入口；用户偏好仍属控制侧。
public struct ActorRoomReceiptExecutor: Sendable {
    private let database: any Database
    private let projectionDelivery: any UserShardProjectionDelivering
    private let timeouts: RoomActivationSQLTimeouts

    public init(database: any Database, projectionDelivery: any UserShardProjectionDelivering,
                timeouts: RoomActivationSQLTimeouts = .default) {
        self.database = database
        self.projectionDelivery = projectionDelivery
        self.timeouts = timeouts
    }

    public func command(_ command: RoomReceiptCommand, token: RoomActivationToken,
                        ingressAt: Date) async throws -> RoomReceiptResult {
        guard token.roomID == command.roomID else { throw RoomActorStateError.activationChanged }
        switch command {
        case .record(let wire):
            do {
                let outcome = try await store(database).recordActivationValidated(
                    command: wire.commandValue(), token: token, now: ingressAt, timeouts: timeouts)
                return .record(.init(outcome))
            } catch ReadReceiptStoreError.ownerChanged {
                // 优化后的回执存储报告逐项所有者错误。
                // 在此逐条房间边界，它表示激活权限已过期，
                // 因此目录必须让位置失效并重新解析。
                throw RoomActorStateError.activationChanged
            } catch let error as ReadReceiptStoreError {
                return .recordFailure(.init(error))
            }
        }
    }

    public func recordBatch(_ batch: ActorReadReceiptRecordBatchWire,
                            scope: RoomActivationWriteScope, ingressTimes: [Date]) async throws -> ActorReadReceiptRecordBatchResultWire {
        guard ingressTimes.count == batch.requests.count,
              ingressTimes.allSatisfy({ $0.timeIntervalSince1970.isFinite }) else {
            throw ActorRoomReceiptWireError.invalidRequest
        }
        let requests = try zip(batch.requests, ingressTimes).map { wire, ingressAt in
            try ReadReceiptRecordRequest(command: wire.commandValue(), now: ingressAt)
        }
        let results = try await store(database).recordBatchActivationValidated(requests,
            scope: scope, timeouts: timeouts)
        return try .init(results, expectedCount: requests.count)
    }

    public func recordBatch(_ batch: ActorReadReceiptRecordBatchWire,
                            scope: RoomActivationWriteScope, ingressAt: Date) async throws -> ActorReadReceiptRecordBatchResultWire {
        try await recordBatch(batch, scope: scope,
            ingressTimes: Array(repeating: ingressAt, count: batch.requests.count))
    }

    public func query(_ query: RoomReceiptQuery, token: RoomActivationToken) async throws -> RoomReceiptResult {
        if case .recover(let request) = query {
            return .recovery(try await store(database).recoverActivationValidated(request,token:token,timeouts:timeouts))
        }
        let reader = ActorRoomQueryExecutor(database: database, timeouts: timeouts)
        return try await reader.withFencedRead(roomIDs: [query.roomID], tokens: [token]) { transaction in
            switch query {
            case .recover: throw ActorRoomReceiptWireError.invalidRequest
            case .readerCandidates(let wire):
                do {
                    let page = try await store(transaction).readerCandidates(roomID: wire.roomID,
                        messageID: wire.messageID, actorUserID: wire.actorUserID,
                        cursor: wire.cursor, pageSize: wire.pageSize)
                    return .readerCandidates(.init(page))
                } catch let error as ReadReceiptStoreError {
                    return .readersFailure(.init(error))
                }
            }
        }
    }

    private func store(_ database: any Database) -> PostgresReadReceiptStore {
        .init(database: database, projectionDelivery: projectionDelivery)
    }
}
