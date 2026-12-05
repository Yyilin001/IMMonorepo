import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore

/// 在已授权的房间执行轮次内处理封闭的来源／目标工作流命令。
/// 同一所有者上的房间对只能通过双房间预留执行器进入。
public struct RoomForwardDomainExecutor: Sendable {
    private let token: RoomActivationToken
    private let exports: PostgresForwardExportStore
    private let receipts: PostgresForwardReceiptStore
    private let importExport: @Sendable (ForwardExport, RoomActivationToken, Date) async throws -> ForwardImportOutcome
    private let now: @Sendable () -> Date

    public init(database: any Database, token: RoomActivationToken,
                importExport: @escaping @Sendable (ForwardExport, RoomActivationToken, Date) async throws -> ForwardImportOutcome,
                now: @escaping @Sendable () -> Date = Date.init) throws {
        self.token = token
        self.exports = try PostgresForwardExportStore(database: database).usingActivationToken(token)
        self.receipts = try PostgresForwardReceiptStore(database: database).usingActivationToken(token)
        self.importExport = importExport
        self.now = now
    }

    /// 生产环境的导入绑定：写入存储将接收、重放、准入、接受和完成
    /// 全部限定到这个确切的目标激活。
    public init(database: any Database, token: RoomActivationToken,
                write: PostgresRoomWriteStore, capacityProfile: CapacityProfile,
                limits: MessageCommandLimits,
                acceptanceIDs: AcceptanceIDFactory = .init(),
                now: @escaping @Sendable () -> Date = Date.init) throws {
        try self.init(database: database, token: token, importExport: { export, token, instant in
            try await write.importForwardExport(export, activationToken: token,
                capacityProfile: capacityProfile, limits: limits,
                identifiers: try acceptanceIDs.make(at: instant), now: instant)
        }, now: now)
    }

    public func execute(_ command: RoomForwardCommand) async throws -> RoomForwardResult {
        guard command.roomID == token.roomID else { throw RoomActorStateError.activationChanged }
        switch command {
        case .sameOwnerPair:
            throw RoomCallFailure.notAccepted(.invalidRequest)
        case .recoverExport(let pair,let action):
            if let outcome=try await exports.recover(pair,action:action) { return .terminalExport(.init(domain:outcome)) }
            return .unresolvedExport
        case .prepareExport(let request):
            let sourceRoute = try RoomShardRoute(shardID: token.owner.shardID,
                                                   epoch: token.owner.epoch)
            let targetRoute = try RoomShardRoute(shardID: request.targetShardID,
                                                   epoch: request.targetEpoch)
            switch try await exports.prepareForDelivery(actorUserID: request.actorUserID,
                operationID: request.operationID, source: request.source,
                sourceRoute: sourceRoute, targetRoomID: request.targetRoomID,
                targetRoute: targetRoute, now: now()) {
            case .export(let value): return .preparedExport(.init(domain: value))
            case .terminal(let value): return .terminalExport(.init(domain: value))
            }
        case .recordReceipt(let request):
            let value = try ForwardTerminalReceipt(exportID: request.exportID,
                payloadDigest: request.payloadDigest, outcome: request.outcome.toDomain())
            try await receipts.record(value, now: now())
            return .receiptRecorded
        case .importExport(let request):
            let value = try request.toDomain()
            guard value.intent.targetRoomID == token.roomID.uuidValue,
                  value.intent.targetShardID == token.owner.shardID,
                  value.intent.targetEpoch == token.owner.epoch else {
                throw RoomActorStateError.activationChanged
            }
            return .imported(.init(domain: try await importExport(value, token, now())))
        }
    }
}
