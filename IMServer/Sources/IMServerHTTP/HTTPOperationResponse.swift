import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

/// 操作接口共用的编解码与错误映射；身份、作用域和业务授权由各路由执行。
func decodeOperationInput<T: Decodable>(_ request: Request) async throws -> T {
    do { return try await request.content.decode(T.self, using: ServerJSON.makeDecoder()) }
    catch is CancellationError { throw CancellationError() }
    catch { throw Abort(.badRequest, headers: [.cacheControl: "no-store"]) }
}

func encodedOperationResponse<T: Encodable>(
    _ value: T, status: HTTPResponse.Status = .ok,
    headers: HTTPFields = [.cacheControl: "no-store", .contentType: "application/json"]
) throws -> Response {
    .init(status: status, headers: headers, body: .init(data: try ServerJSON.encode(value)))
}

protocol HTTPOperationResult: Encodable, Sendable {
    var httpRetryHint: MessageOperationRetryHint? { get }
}

func respondOperation<T: HTTPOperationResult>(
    _ operation: () async throws -> T
) async throws -> Response {
    do {
        let result = try await operation()
        var headers: HTTPFields = [.cacheControl: "no-store", .contentType: "application/json"]
        var status: HTTPResponse.Status = .ok
        if let hint = result.httpRetryHint {
            status = hint.reason == .rateLimited ? .tooManyRequests : .serviceUnavailable
            if let delay = hint.retryAfterMilliseconds { headers[.retryAfter] = String((delay + 999) / 1000) }
        }
        return try encodedOperationResponse(result, status: status, headers: headers)
    } catch is CancellationError { throw CancellationError() }
    catch { throw Abort(.serviceUnavailable, headers: [.cacheControl: "no-store"]) }
}

extension MembershipRecoveryResult: HTTPOperationResult {
    var httpRetryHint: MessageOperationRetryHint? {
        if case .deferred(let hint) = self { return hint }
        return nil
    }
}

extension MemberAdministrationRecoveryResult: HTTPOperationResult {
    var httpRetryHint: MessageOperationRetryHint? {
        if case .deferred(let hint) = self { return hint }
        return nil
    }
}

extension MessageModerationRecoveryResult: HTTPOperationResult {
    var httpRetryHint: MessageOperationRetryHint? {
        if case .deferred(let hint) = self { return hint }
        return nil
    }
}

extension SocialOperationRecoveryResult: HTTPOperationResult {
    var httpRetryHint: MessageOperationRetryHint? {
        if case .deferred(let hint) = self { return hint }
        return nil
    }
}

extension AccountPreferenceRecoveryResult: HTTPOperationResult {
    var httpRetryHint: MessageOperationRetryHint? {
        if case .deferred(let hint) = self { return hint }
        return nil
    }
}

extension GroupCapabilityRecoveryResult: HTTPOperationResult {
    var httpRetryHint: MessageOperationRetryHint? {
        if case .deferred(let hint) = self { return hint }
        return nil
    }
}

extension GroupInvitationOperationRecoveryResult: HTTPOperationResult {
    var httpRetryHint: MessageOperationRetryHint? {
        if case .deferred(let hint) = self { return hint }
        return nil
    }
}

extension ForwardPlanRecoveryResult: HTTPOperationResult {
    var httpRetryHint: MessageOperationRetryHint? {
        if case .deferred(let hint) = self { return hint }
        return nil
    }
}

extension MessageMutationRecoveryResult: HTTPOperationResult {
    var httpRetryHint: MessageOperationRetryHint? {
        if case .deferred(let hint) = self { return hint }
        return nil
    }
}

extension GroupCreationOperationResult: HTTPOperationResult {
    var httpRetryHint: MessageOperationRetryHint? {
        if case .deferred(let hint) = self { return hint }
        return nil
    }
}
