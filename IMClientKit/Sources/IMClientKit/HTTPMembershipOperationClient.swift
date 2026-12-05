import Foundation
import IMCore

public protocol MembershipOperationClient:Sendable {
    func admit(_ intent:MembershipIntent) async throws -> MembershipAdmissionResult
    func submit(_ command:MembershipOperationCommand) async throws -> MembershipRecoveryResult
    func recover(_ command:MembershipOperationCommand,action:OperationRecoveryRequest.Action) async throws -> MembershipRecoveryResult
}
public struct HTTPMembershipOperationClient:MembershipOperationClient {
    private let http: AccountOperationHTTP
    public init(baseURL:URL,credentials:any ClientMediaEdgeCredentialProvider,transport:any ClientMediaEdgeHTTPTransport) throws {
        http = try AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func admit(_ intent:MembershipIntent) async throws -> MembershipAdmissionResult {
        let response = try await http.post("api/rooms/\(intent.roomID.rawValue)/membership/admissions", body: JSONEncoder().encode(intent), limit: 4_096)
        let result = try response.decode(MembershipAdmissionResult.self)
        if case .admitted(let admission)=result,!admission.validates(intent:intent) { throw MembershipOperationValidationError.invalidAdmission }
        return result
    }
    public func submit(_ command:MembershipOperationCommand) async throws -> MembershipRecoveryResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:MembershipOperationCommand,action:OperationRecoveryRequest.Action) async throws -> MembershipRecoveryResult {
        let request=try MembershipRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(request),action:"operations/recover")
    }
    private func send(command:MembershipOperationCommand,body:Data,action:String) async throws -> MembershipRecoveryResult {
        let response = try await http.post("api/rooms/\(command.intent.roomID.rawValue)/membership/\(action)", body: body, limit: 4_096)
        let identity=try command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(MembershipRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: MembershipRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw MembershipOperationValidationError.invalidReceipt }
        return result
    }
}
