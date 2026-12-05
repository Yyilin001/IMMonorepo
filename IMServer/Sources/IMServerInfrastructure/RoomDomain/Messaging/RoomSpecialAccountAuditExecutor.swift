import IMServerContracts
import Foundation
import IMActorContracts

/// 服务角色检查位于认证边界。此执行器独立于报文提供的所有字段
/// 绑定其房间权限。
public struct RoomSpecialAccountAuditExecutor: Sendable {
    private let token: RoomActivationToken
    private let store: PostgresSpecialAccountMessagingStore
    private let now: @Sendable () -> Date

    public init(token: RoomActivationToken, store: PostgresSpecialAccountMessagingStore,
                now: @escaping @Sendable () -> Date = Date.init) throws {
        self.token = token
        self.store = store.usingActivationScope(try .init(tokens: [token]))
        self.now = now
    }

    public func execute(_ request: ActorSpecialAccountAuditWire) async throws -> ActorSpecialAccountAuditResultWire {
        guard request.roomID == token.roomID else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        do {
            let input = try request.toDomain()
            try await store.record(request: input.request, account: input.account,
                                   roomID: input.roomID, outcome: input.outcome, now: now())
            return .recorded
        } catch let error as SpecialAccountMessagingError {
            return .failure(.init(error))
        }
    }
}

public extension ActorSpecialAccountFailureWire {
    init(_ error: SpecialAccountMessagingError) {
        switch error {
        case .invalidRequest: self = .invalidRequest
        case .accountUnavailable: self = .accountUnavailable
        case .deliveryDenied: self = .deliveryDenied
        case .idempotencyConflict: self = .idempotencyConflict
        case .unavailable: self = .unavailable
        case .corruptPersistenceState: self = .corruptPersistenceState
        }
    }

    func domainError() -> SpecialAccountMessagingError {
        switch self {
        case .invalidRequest: .invalidRequest
        case .accountUnavailable: .accountUnavailable
        case .deliveryDenied: .deliveryDenied
        case .idempotencyConflict: .idempotencyConflict
        case .unavailable: .unavailable
        case .corruptPersistenceState: .corruptPersistenceState
        }
    }
}
