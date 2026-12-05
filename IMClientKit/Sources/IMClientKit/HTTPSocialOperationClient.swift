import Foundation
import IMCore

public protocol SocialOperationClient:Sendable {
    func baseline(targetUserID:UserID) async throws -> SocialOperationSnapshot
    func submit(_ command:SocialOperationCommand) async throws -> SocialOperationRecoveryResult
    func recover(_ command:SocialOperationCommand,action:OperationRecoveryRequest.Action) async throws -> SocialOperationRecoveryResult
}
public struct HTTPSocialOperationClient:SocialOperationClient {
    private let http: AccountOperationHTTP
    public init(baseURL:URL,credentials:any ClientMediaEdgeCredentialProvider,transport:any ClientMediaEdgeHTTPTransport) throws {
        http = try AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func baseline(targetUserID:UserID) async throws -> SocialOperationSnapshot {
        let response = try await http.get("api/social/targets/\(targetUserID.rawValue)/baseline")
        let snapshot = try response.decode(SocialOperationSnapshot.self)
        guard snapshot.targetUserID==targetUserID else { throw SocialOperationValidationError.invalidSnapshot }
        return snapshot
    }
    public func submit(_ command:SocialOperationCommand) async throws -> SocialOperationRecoveryResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:SocialOperationCommand,action:OperationRecoveryRequest.Action) async throws -> SocialOperationRecoveryResult {
        let request=try SocialOperationRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(request),action:"recover")
    }
    private func send(command:SocialOperationCommand,body:Data,action:String) async throws -> SocialOperationRecoveryResult {
        let response = try await http.post("api/social/operations/\(action)", body: body, limit: 4_096)
        let identity=try command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(SocialOperationRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: SocialOperationRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw SocialOperationValidationError.invalidReceipt }
        return result
    }
}
