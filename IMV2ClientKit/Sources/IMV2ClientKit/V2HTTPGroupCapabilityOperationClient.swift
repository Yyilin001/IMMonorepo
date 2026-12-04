import Foundation
import IMV2Core

public protocol V2GroupCapabilityOperationClient:Sendable {
    func pinBaseline(roomID:RoomID,messageID:MessageID) async throws -> V2PinnedMessageBaseline
    func admit(_ intent:V2GroupCapabilityIntent) async throws -> V2GroupCapabilityAdmissionResult
    func submit(_ command:V2GroupCapabilityCommand) async throws -> V2GroupCapabilityRecoveryResult
    func recover(_ command:V2GroupCapabilityCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2GroupCapabilityRecoveryResult
}
public struct V2HTTPGroupCapabilityOperationClient:V2GroupCapabilityOperationClient {
    private let http: V2AccountOperationHTTP
    public init(baseURL:URL,credentials:any V2ClientMediaEdgeCredentialProvider,transport:any V2ClientMediaEdgeHTTPTransport) throws {
        http = try V2AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func pinBaseline(roomID:RoomID,messageID:MessageID) async throws -> V2PinnedMessageBaseline {
        guard roomID.uuidValue != nil,messageID.uuidValue != nil else { throw V2GroupCapabilityValidationError.invalidIntent }
        let response = try await http.get("v2/rooms/\(roomID.rawValue)/messages/\(messageID.rawValue)/pin-baseline", sendsJSONContentType: false)
        let baseline = try response.decode(V2PinnedMessageBaseline.self)
        guard baseline.roomID==roomID,baseline.messageID==messageID,baseline.roomSequence<=UInt64(Int64.max) else { throw V2GroupCapabilityValidationError.invalidReceipt }
        return baseline
    }
    public func admit(_ intent:V2GroupCapabilityIntent) async throws -> V2GroupCapabilityAdmissionResult {
        let response = try await http.post("v2/rooms/\(intent.roomID.rawValue)/group-capability-operations/admissions", body: JSONEncoder().encode(intent), limit: 32_768)
        let result = try response.decode(V2GroupCapabilityAdmissionResult.self)
        if case .admitted(let admission)=result,!admission.validates(intent:intent) { throw V2GroupCapabilityValidationError.invalidAdmission }
        return result
    }
    public func submit(_ command:V2GroupCapabilityCommand) async throws -> V2GroupCapabilityRecoveryResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:V2GroupCapabilityCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2GroupCapabilityRecoveryResult {
        let request=try V2GroupCapabilityRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(request),action:"operations/recover")
    }
    private func send(command:V2GroupCapabilityCommand,body:Data,action:String) async throws -> V2GroupCapabilityRecoveryResult {
        let response = try await http.post("v2/rooms/\(command.intent.roomID.rawValue)/group-capability-operations/\(action)", body: body, limit: 32_768)
        let identity=command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(V2GroupCapabilityRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: V2GroupCapabilityRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw V2GroupCapabilityValidationError.invalidReceipt }
        return result
    }
}
