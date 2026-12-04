import Foundation
import IMV2Core

public protocol V2MembershipOperationClient:Sendable {
    func admit(_ intent:V2MembershipIntent) async throws -> V2MembershipAdmissionResult
    func submit(_ command:V2MembershipOperationCommand) async throws -> V2MembershipRecoveryResult
    func recover(_ command:V2MembershipOperationCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2MembershipRecoveryResult
}
public struct V2HTTPMembershipOperationClient:V2MembershipOperationClient {
    private let http: V2AccountOperationHTTP
    public init(baseURL:URL,credentials:any V2ClientMediaEdgeCredentialProvider,transport:any V2ClientMediaEdgeHTTPTransport) throws {
        http = try V2AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func admit(_ intent:V2MembershipIntent) async throws -> V2MembershipAdmissionResult {
        let response = try await http.post("v2/rooms/\(intent.roomID.rawValue)/membership/admissions", body: JSONEncoder().encode(intent), limit: 4_096)
        let result = try response.decode(V2MembershipAdmissionResult.self)
        if case .admitted(let admission)=result,!admission.validates(intent:intent) { throw V2MembershipOperationValidationError.invalidAdmission }
        return result
    }
    public func submit(_ command:V2MembershipOperationCommand) async throws -> V2MembershipRecoveryResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:V2MembershipOperationCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2MembershipRecoveryResult {
        let request=try V2MembershipRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(request),action:"operations/recover")
    }
    private func send(command:V2MembershipOperationCommand,body:Data,action:String) async throws -> V2MembershipRecoveryResult {
        let response = try await http.post("v2/rooms/\(command.intent.roomID.rawValue)/membership/\(action)", body: body, limit: 4_096)
        let identity=try command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(V2MembershipRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: V2MembershipRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw V2MembershipOperationValidationError.invalidReceipt }
        return result
    }
}
