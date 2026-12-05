import Foundation
import IMCore

public protocol AccountPreferenceClient:Sendable {
    func baseline(kind:OperationKind) async throws -> AccountPreferenceSnapshot
    func submit(_ command:AccountPreferenceCommand) async throws -> AccountPreferenceRecoveryResult
    func recover(_ command:AccountPreferenceCommand,action:OperationRecoveryRequest.Action) async throws -> AccountPreferenceRecoveryResult
}
public struct HTTPAccountPreferenceOperationClient:AccountPreferenceClient {
    private let http: AccountOperationHTTP
    public init(baseURL:URL,credentials:any ClientMediaEdgeCredentialProvider,transport:any ClientMediaEdgeHTTPTransport) throws {
        http = try AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func baseline(kind:OperationKind) async throws -> AccountPreferenceSnapshot {
        let response = try await http.get("api/account-preferences/\(kind.rawValue)/baseline")
        let snapshot = try response.decode(AccountPreferenceSnapshot.self)
        guard snapshot.value.kind==kind else { throw AccountPreferenceValidationError.invalidSnapshot }
        return snapshot
    }
    public func submit(_ command:AccountPreferenceCommand) async throws -> AccountPreferenceRecoveryResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:AccountPreferenceCommand,action:OperationRecoveryRequest.Action) async throws -> AccountPreferenceRecoveryResult {
        let request=try AccountPreferenceRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(request),action:"recover")
    }
    private func send(command:AccountPreferenceCommand,body:Data,action:String) async throws -> AccountPreferenceRecoveryResult {
        let response = try await http.post("api/account-preferences/operations/\(action)", body: body, limit: 4_096)
        let identity=try command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(AccountPreferenceRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: AccountPreferenceRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw AccountPreferenceValidationError.invalidReceipt }
        return result
    }
}
