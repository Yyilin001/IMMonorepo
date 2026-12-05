import Foundation
import IMCore

public protocol GroupCapabilityOperationClient:Sendable {
    func pinBaseline(roomID:RoomID,messageID:MessageID) async throws -> PinnedMessageBaseline
    func admit(_ intent:GroupCapabilityIntent) async throws -> GroupCapabilityAdmissionResult
    func submit(_ command:GroupCapabilityCommand) async throws -> GroupCapabilityRecoveryResult
    func recover(_ command:GroupCapabilityCommand,action:OperationRecoveryRequest.Action) async throws -> GroupCapabilityRecoveryResult
}
public struct HTTPGroupCapabilityOperationClient:GroupCapabilityOperationClient {
    private let http: AccountOperationHTTP
    public init(baseURL:URL,credentials:any ClientMediaEdgeCredentialProvider,transport:any ClientMediaEdgeHTTPTransport) throws {
        http = try AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func pinBaseline(roomID:RoomID,messageID:MessageID) async throws -> PinnedMessageBaseline {
        guard roomID.uuidValue != nil,messageID.uuidValue != nil else { throw GroupCapabilityValidationError.invalidIntent }
        let response = try await http.get("api/rooms/\(roomID.rawValue)/messages/\(messageID.rawValue)/pin-baseline", sendsJSONContentType: false)
        let baseline = try response.decode(PinnedMessageBaseline.self)
        guard baseline.roomID==roomID,baseline.messageID==messageID,baseline.roomSequence<=UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidReceipt }
        return baseline
    }
    public func admit(_ intent:GroupCapabilityIntent) async throws -> GroupCapabilityAdmissionResult {
        let response = try await http.post("api/rooms/\(intent.roomID.rawValue)/group-capability-operations/admissions", body: JSONEncoder().encode(intent), limit: 32_768)
        let result = try response.decode(GroupCapabilityAdmissionResult.self)
        if case .admitted(let admission)=result,!admission.validates(intent:intent) { throw GroupCapabilityValidationError.invalidAdmission }
        return result
    }
    public func submit(_ command:GroupCapabilityCommand) async throws -> GroupCapabilityRecoveryResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:GroupCapabilityCommand,action:OperationRecoveryRequest.Action) async throws -> GroupCapabilityRecoveryResult {
        let request=try GroupCapabilityRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(request),action:"operations/recover")
    }
    private func send(command:GroupCapabilityCommand,body:Data,action:String) async throws -> GroupCapabilityRecoveryResult {
        let response = try await http.post("api/rooms/\(command.intent.roomID.rawValue)/group-capability-operations/\(action)", body: body, limit: 32_768)
        let identity=command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(GroupCapabilityRecoveryResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: GroupCapabilityRecoveryResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw GroupCapabilityValidationError.invalidReceipt }
        return result
    }
}
