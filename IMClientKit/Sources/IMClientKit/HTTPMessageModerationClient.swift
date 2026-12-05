import Foundation
import IMCore

public protocol MessageModerationOperationClient:Sendable {
    func baseline(roomID:RoomID,messageID:MessageID) async throws -> MessageModerationBaseline
    func admit(_ intent:MessageModerationIntent) async throws -> MessageModerationAdmissionResult
    func submit(_ command:MessageModerationCommand) async throws -> MessageModerationRecoveryResult
    func recover(_ intent:MessageModerationIntent,action:OperationRecoveryRequest.Action) async throws -> MessageModerationRecoveryResult
}
public struct HTTPMessageModerationClient:MessageModerationOperationClient {
    private let http: AccountOperationHTTP
    public init(baseURL:URL,credentials:any ClientMediaEdgeCredentialProvider,transport:any ClientMediaEdgeHTTPTransport) throws {
        http = try AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func baseline(roomID:RoomID,messageID:MessageID) async throws -> MessageModerationBaseline {
        let response = try await http.get("api/rooms/\(roomID.rawValue)/messages/\(messageID.rawValue)/moderation-baseline")
        let baseline = try response.decode(MessageModerationBaseline.self)
        guard baseline.roomID==roomID,baseline.messageID==messageID else { throw OperationWorkError.identityConflict }
        return baseline
    }
    public func admit(_ intent:MessageModerationIntent) async throws -> MessageModerationAdmissionResult {
        let response = try await http.post("api/rooms/\(intent.roomID.rawValue)/message-moderation-operations/admissions", body: JSONEncoder().encode(intent), limit: 4_096)
        let result = try response.decode(MessageModerationAdmissionResult.self)
        if case .admitted(let admission)=result,!admission.validates(intent:intent) { throw MessageModerationValidationError.invalidAdmission }
        if case .terminal(let receipt)=result,!receipt.validates(intent:intent) { throw MessageModerationValidationError.invalidReceipt }
        return result
    }
    public func submit(_ command:MessageModerationCommand) async throws -> MessageModerationRecoveryResult {
        try await send(intent:command.intent,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ intent:MessageModerationIntent,action:OperationRecoveryRequest.Action) async throws -> MessageModerationRecoveryResult {
        let request=MessageModerationRecoveryRequest(intent:intent,action:action)
        return try await send(intent:intent,body:JSONEncoder().encode(request),action:"operations/recover")
    }
    private func send(intent:MessageModerationIntent,body:Data,action:String) async throws -> MessageModerationRecoveryResult {
        let response = try await http.post("api/rooms/\(intent.roomID.rawValue)/message-moderation-operations/\(action)", body: body, limit: 4_096)
        let identity=try intent.identity,fingerprint=try intent.fingerprint
        let result = try response.operation(MessageModerationRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: MessageModerationRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(intent:intent) { throw MessageModerationValidationError.invalidReceipt }
        return result
    }
}
