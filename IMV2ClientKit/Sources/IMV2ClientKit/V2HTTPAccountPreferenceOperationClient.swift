import Foundation
import IMV2Core

public protocol V2AccountPreferenceClient:Sendable {
    func baseline(kind:V2OperationKind) async throws -> V2AccountPreferenceSnapshot
    func submit(_ command:V2AccountPreferenceCommand) async throws -> V2AccountPreferenceRecoveryResult
    func recover(_ command:V2AccountPreferenceCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2AccountPreferenceRecoveryResult
}
public struct V2HTTPAccountPreferenceOperationClient:V2AccountPreferenceClient {
    private let http: V2AccountOperationHTTP
    public init(baseURL:URL,credentials:any V2ClientMediaEdgeCredentialProvider,transport:any V2ClientMediaEdgeHTTPTransport) throws {
        http = try V2AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func baseline(kind:V2OperationKind) async throws -> V2AccountPreferenceSnapshot {
        let response = try await http.get("v2/account-preferences/\(kind.rawValue)/baseline")
        let snapshot = try response.decode(V2AccountPreferenceSnapshot.self)
        guard snapshot.value.kind==kind else { throw V2AccountPreferenceValidationError.invalidSnapshot }
        return snapshot
    }
    public func submit(_ command:V2AccountPreferenceCommand) async throws -> V2AccountPreferenceRecoveryResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:V2AccountPreferenceCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2AccountPreferenceRecoveryResult {
        let request=try V2AccountPreferenceRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(request),action:"recover")
    }
    private func send(command:V2AccountPreferenceCommand,body:Data,action:String) async throws -> V2AccountPreferenceRecoveryResult {
        let response = try await http.post("v2/account-preferences/operations/\(action)", body: body, limit: 4_096)
        let identity=try command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(V2AccountPreferenceRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: V2AccountPreferenceRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw V2AccountPreferenceValidationError.invalidReceipt }
        return result
    }
}
