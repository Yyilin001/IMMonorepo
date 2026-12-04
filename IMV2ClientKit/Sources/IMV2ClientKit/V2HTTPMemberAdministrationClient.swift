import Foundation
import IMV2Core

public protocol V2MemberAdministrationOperationClient:Sendable {
    func admit(_ intent:V2MemberAdministrationIntent) async throws -> V2MemberAdministrationAdmissionResult
    func submit(_ command:V2MemberAdministrationCommand) async throws -> V2MemberAdministrationRecoveryResult
    func recover(_ command:V2MemberAdministrationCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2MemberAdministrationRecoveryResult
}
public struct V2HTTPMemberAdministrationClient:V2MemberAdministrationOperationClient {
    private let http: V2AccountOperationHTTP
    public init(baseURL:URL,credentials:any V2ClientMediaEdgeCredentialProvider,transport:any V2ClientMediaEdgeHTTPTransport) throws {
        http = try V2AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func admit(_ intent:V2MemberAdministrationIntent) async throws -> V2MemberAdministrationAdmissionResult {
        let response = try await http.post("v2/rooms/\(intent.roomID.rawValue)/member-administration/admissions", body: JSONEncoder().encode(intent), limit: 4_096)
        let result = try response.decode(V2MemberAdministrationAdmissionResult.self)
        if case .admitted(let admission)=result,!admission.validates(intent:intent) { throw V2MemberAdministrationValidationError.invalidAdmission }
        return result
    }
    public func submit(_ command:V2MemberAdministrationCommand) async throws -> V2MemberAdministrationRecoveryResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:V2MemberAdministrationCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2MemberAdministrationRecoveryResult {
        let request=try V2MemberAdministrationRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(request),action:"operations/recover")
    }
    private func send(command:V2MemberAdministrationCommand,body:Data,action:String) async throws -> V2MemberAdministrationRecoveryResult {
        let response = try await http.post("v2/rooms/\(command.intent.roomID.rawValue)/member-administration/\(action)", body: body, limit: 4_096)
        let identity=try command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(V2MemberAdministrationRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: V2MemberAdministrationRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw V2MemberAdministrationValidationError.invalidReceipt }
        return result
    }
}
