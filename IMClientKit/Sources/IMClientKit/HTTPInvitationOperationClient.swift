import Foundation
import IMCore

public protocol InvitationOperationClient:Sendable {
    func admit(_ request:GroupInvitationAdmissionRequest) async throws -> GroupInvitationAdmissionResult
    func submit(_ submission:GroupInvitationSubmission) async throws -> GroupInvitationOperationRecoveryResult
    func baseline(roomID:RoomID) async throws -> GroupInvitationOperationBaseline
    func recover(_ intent:GroupInvitationOperationIntent,action:OperationRecoveryRequest.Action) async throws -> GroupInvitationOperationRecoveryResult
}
public struct HTTPInvitationOperationClient:InvitationOperationClient {
    private let http: AccountOperationHTTP
    public init(baseURL:URL,credentials:any ClientMediaEdgeCredentialProvider,transport:any ClientMediaEdgeHTTPTransport) throws {
        http = try AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func baseline(roomID:RoomID) async throws -> GroupInvitationOperationBaseline {
        let response = try await http.get("api/rooms/\(roomID.rawValue)/invitation-operations/baseline")
        let baseline = try response.decode(GroupInvitationOperationBaseline.self)
        guard baseline.roomID==roomID else {throw GroupInvitationOperationValidationError.invalidIntent};return baseline
    }
    public func admit(_ request:GroupInvitationAdmissionRequest) async throws -> GroupInvitationAdmissionResult {
        let intent=request.intent
        let response = try await http.post("api/rooms/\(intent.roomID.rawValue)/invitation-operations/admissions", body: JSONEncoder().encode(request), limit: 8_192)
        let result = try response.decode(GroupInvitationAdmissionResult.self)
        switch result {
        case .admitted(let admission):guard admission.validates(intent:intent) else {throw GroupInvitationOperationValidationError.invalidAdmission}
        case .terminal(let receipt):guard receipt.validates(intent:intent) else {throw GroupInvitationOperationValidationError.invalidReceipt}
        default:break
        };return result
    }
    public func submit(_ submission:GroupInvitationSubmission) async throws -> GroupInvitationOperationRecoveryResult {
        try await send(intent:submission.command.intent,body:JSONEncoder().encode(submission),action:"submit")
    }
    public func recover(_ intent:GroupInvitationOperationIntent,action:OperationRecoveryRequest.Action) async throws -> GroupInvitationOperationRecoveryResult {
        try await send(intent:intent,body:JSONEncoder().encode(GroupInvitationRecoveryRequest(intent:intent,action:action)),action:"operations/recover")
    }
    private func send(intent:GroupInvitationOperationIntent,body:Data,action:String) async throws -> GroupInvitationOperationRecoveryResult {
        let response = try await http.post("api/rooms/\(intent.roomID.rawValue)/invitation-operations/\(action)", body: body, limit: 8_192)
        let identity=intent.identity,fingerprint=try intent.fingerprint
        let result = try response.operation(GroupInvitationOperationRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: GroupInvitationOperationRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(intent:intent) { throw GroupInvitationOperationValidationError.invalidReceipt }
        return result
    }
}
