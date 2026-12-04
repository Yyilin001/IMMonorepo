import Foundation
import IMV2Core

public protocol V2MessageModerationOperationClient:Sendable {
    func baseline(roomID:RoomID,messageID:MessageID) async throws -> V2MessageModerationBaseline
    func admit(_ intent:V2MessageModerationIntent) async throws -> V2MessageModerationAdmissionResult
    func submit(_ command:V2MessageModerationCommand) async throws -> V2MessageModerationRecoveryResult
    func recover(_ intent:V2MessageModerationIntent,action:V2OperationRecoveryRequest.Action) async throws -> V2MessageModerationRecoveryResult
}
public struct V2HTTPMessageModerationClient:V2MessageModerationOperationClient {
    private let http: V2AccountOperationHTTP
    public init(baseURL:URL,credentials:any V2ClientMediaEdgeCredentialProvider,transport:any V2ClientMediaEdgeHTTPTransport) throws {
        http = try V2AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func baseline(roomID:RoomID,messageID:MessageID) async throws -> V2MessageModerationBaseline {
        let response = try await http.get("v2/rooms/\(roomID.rawValue)/messages/\(messageID.rawValue)/moderation-baseline")
        let baseline = try response.decode(V2MessageModerationBaseline.self)
        guard baseline.roomID==roomID,baseline.messageID==messageID else { throw V2OperationWorkError.identityConflict }
        return baseline
    }
    public func admit(_ intent:V2MessageModerationIntent) async throws -> V2MessageModerationAdmissionResult {
        let response = try await http.post("v2/rooms/\(intent.roomID.rawValue)/message-moderation-operations/admissions", body: JSONEncoder().encode(intent), limit: 4_096)
        let result = try response.decode(V2MessageModerationAdmissionResult.self)
        if case .admitted(let admission)=result,!admission.validates(intent:intent) { throw V2MessageModerationValidationError.invalidAdmission }
        if case .terminal(let receipt)=result,!receipt.validates(intent:intent) { throw V2MessageModerationValidationError.invalidReceipt }
        return result
    }
    public func submit(_ command:V2MessageModerationCommand) async throws -> V2MessageModerationRecoveryResult {
        try await send(intent:command.intent,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ intent:V2MessageModerationIntent,action:V2OperationRecoveryRequest.Action) async throws -> V2MessageModerationRecoveryResult {
        let request=V2MessageModerationRecoveryRequest(intent:intent,action:action)
        return try await send(intent:intent,body:JSONEncoder().encode(request),action:"operations/recover")
    }
    private func send(intent:V2MessageModerationIntent,body:Data,action:String) async throws -> V2MessageModerationRecoveryResult {
        let response = try await http.post("v2/rooms/\(intent.roomID.rawValue)/message-moderation-operations/\(action)", body: body, limit: 4_096)
        let identity=try intent.identity,fingerprint=try intent.fingerprint
        let result = try response.operation(V2MessageModerationRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: V2MessageModerationRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(intent:intent) { throw V2MessageModerationValidationError.invalidReceipt }
        return result
    }
}
