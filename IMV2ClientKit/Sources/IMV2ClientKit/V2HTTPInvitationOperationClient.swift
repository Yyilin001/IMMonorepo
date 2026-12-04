import Foundation
import IMV2Core

public protocol V2InvitationOperationClient:Sendable {
    func admit(_ request:V2GroupInvitationAdmissionRequest) async throws -> V2GroupInvitationAdmissionResult
    func submit(_ submission:V2GroupInvitationSubmission) async throws -> V2GroupInvitationOperationRecoveryResult
    func baseline(roomID:RoomID) async throws -> V2GroupInvitationOperationBaseline
    func recover(_ intent:V2GroupInvitationOperationIntent,action:V2OperationRecoveryRequest.Action) async throws -> V2GroupInvitationOperationRecoveryResult
}
public struct V2HTTPInvitationOperationClient:V2InvitationOperationClient {
    private let http: V2AccountOperationHTTP
    public init(baseURL:URL,credentials:any V2ClientMediaEdgeCredentialProvider,transport:any V2ClientMediaEdgeHTTPTransport) throws {
        http = try V2AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func baseline(roomID:RoomID) async throws -> V2GroupInvitationOperationBaseline {
        let response = try await http.get("v2/rooms/\(roomID.rawValue)/invitation-operations/baseline")
        let baseline = try response.decode(V2GroupInvitationOperationBaseline.self)
        guard baseline.roomID==roomID else {throw V2GroupInvitationOperationValidationError.invalidIntent};return baseline
    }
    public func admit(_ request:V2GroupInvitationAdmissionRequest) async throws -> V2GroupInvitationAdmissionResult {
        let intent=request.intent
        let response = try await http.post("v2/rooms/\(intent.roomID.rawValue)/invitation-operations/admissions", body: JSONEncoder().encode(request), limit: 8_192)
        let result = try response.decode(V2GroupInvitationAdmissionResult.self)
        switch result {
        case .admitted(let admission):guard admission.validates(intent:intent) else {throw V2GroupInvitationOperationValidationError.invalidAdmission}
        case .terminal(let receipt):guard receipt.validates(intent:intent) else {throw V2GroupInvitationOperationValidationError.invalidReceipt}
        default:break
        };return result
    }
    public func submit(_ submission:V2GroupInvitationSubmission) async throws -> V2GroupInvitationOperationRecoveryResult {
        try await send(intent:submission.command.intent,body:JSONEncoder().encode(submission),action:"submit")
    }
    public func recover(_ intent:V2GroupInvitationOperationIntent,action:V2OperationRecoveryRequest.Action) async throws -> V2GroupInvitationOperationRecoveryResult {
        try await send(intent:intent,body:JSONEncoder().encode(V2GroupInvitationRecoveryRequest(intent:intent,action:action)),action:"operations/recover")
    }
    private func send(intent:V2GroupInvitationOperationIntent,body:Data,action:String) async throws -> V2GroupInvitationOperationRecoveryResult {
        let response = try await http.post("v2/rooms/\(intent.roomID.rawValue)/invitation-operations/\(action)", body: body, limit: 8_192)
        let identity=intent.identity,fingerprint=try intent.fingerprint
        let result = try response.operation(V2GroupInvitationOperationRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: V2GroupInvitationOperationRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(intent:intent) { throw V2GroupInvitationOperationValidationError.invalidReceipt }
        return result
    }
}
