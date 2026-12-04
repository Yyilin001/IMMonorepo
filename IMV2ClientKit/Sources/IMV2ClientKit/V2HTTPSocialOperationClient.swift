import Foundation
import IMV2Core

public protocol V2SocialOperationClient:Sendable {
    func baseline(targetUserID:UserID) async throws -> V2SocialOperationSnapshot
    func submit(_ command:V2SocialOperationCommand) async throws -> V2SocialOperationRecoveryResult
    func recover(_ command:V2SocialOperationCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2SocialOperationRecoveryResult
}
public struct V2HTTPSocialOperationClient:V2SocialOperationClient {
    private let http: V2AccountOperationHTTP
    public init(baseURL:URL,credentials:any V2ClientMediaEdgeCredentialProvider,transport:any V2ClientMediaEdgeHTTPTransport) throws {
        http = try V2AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func baseline(targetUserID:UserID) async throws -> V2SocialOperationSnapshot {
        let response = try await http.get("v2/social/targets/\(targetUserID.rawValue)/baseline")
        let snapshot = try response.decode(V2SocialOperationSnapshot.self)
        guard snapshot.targetUserID==targetUserID else { throw V2SocialOperationValidationError.invalidSnapshot }
        return snapshot
    }
    public func submit(_ command:V2SocialOperationCommand) async throws -> V2SocialOperationRecoveryResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:V2SocialOperationCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2SocialOperationRecoveryResult {
        let request=try V2SocialOperationRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(request),action:"recover")
    }
    private func send(command:V2SocialOperationCommand,body:Data,action:String) async throws -> V2SocialOperationRecoveryResult {
        let response = try await http.post("v2/social/operations/\(action)", body: body, limit: 4_096)
        let identity=try command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(V2SocialOperationRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: V2SocialOperationRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw V2SocialOperationValidationError.invalidReceipt }
        return result
    }
}
