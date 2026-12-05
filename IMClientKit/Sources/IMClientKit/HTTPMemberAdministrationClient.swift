import Foundation
import IMCore

public protocol MemberAdministrationOperationClient:Sendable {
    func admit(_ intent:MemberAdministrationIntent) async throws -> MemberAdministrationAdmissionResult
    func submit(_ command:MemberAdministrationCommand) async throws -> MemberAdministrationRecoveryResult
    func recover(_ command:MemberAdministrationCommand,action:OperationRecoveryRequest.Action) async throws -> MemberAdministrationRecoveryResult
}
public struct HTTPMemberAdministrationClient:MemberAdministrationOperationClient {
    private let http: AccountOperationHTTP
    public init(baseURL:URL,credentials:any ClientMediaEdgeCredentialProvider,transport:any ClientMediaEdgeHTTPTransport) throws {
        http = try AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func admit(_ intent:MemberAdministrationIntent) async throws -> MemberAdministrationAdmissionResult {
        let response = try await http.post("api/rooms/\(intent.roomID.rawValue)/member-administration/admissions", body: JSONEncoder().encode(intent), limit: 4_096)
        let result = try response.decode(MemberAdministrationAdmissionResult.self)
        if case .admitted(let admission)=result,!admission.validates(intent:intent) { throw MemberAdministrationValidationError.invalidAdmission }
        return result
    }
    public func submit(_ command:MemberAdministrationCommand) async throws -> MemberAdministrationRecoveryResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:MemberAdministrationCommand,action:OperationRecoveryRequest.Action) async throws -> MemberAdministrationRecoveryResult {
        let request=try MemberAdministrationRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(request),action:"operations/recover")
    }
    private func send(command:MemberAdministrationCommand,body:Data,action:String) async throws -> MemberAdministrationRecoveryResult {
        let response = try await http.post("api/rooms/\(command.intent.roomID.rawValue)/member-administration/\(action)", body: body, limit: 4_096)
        let identity=try command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(MemberAdministrationRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: MemberAdministrationRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw MemberAdministrationValidationError.invalidReceipt }
        return result
    }
}
