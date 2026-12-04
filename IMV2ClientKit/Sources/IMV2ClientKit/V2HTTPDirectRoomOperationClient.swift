import Foundation
import IMV2Core

public protocol V2DirectRoomOperationClient:Sendable {
    func submit(_ command:V2DirectRoomOperationCommand) async throws -> V2DirectRoomOperationResult
    func recover(_ command:V2DirectRoomOperationCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2DirectRoomOperationResult
}
public struct V2HTTPDirectRoomOperationClient:V2DirectRoomOperationClient {
    private let http: V2AccountOperationHTTP
    public init(baseURL:URL,credentials:any V2ClientMediaEdgeCredentialProvider,transport:any V2ClientMediaEdgeHTTPTransport) throws {
        http = try V2AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func submit(_ command:V2DirectRoomOperationCommand) async throws -> V2DirectRoomOperationResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:V2DirectRoomOperationCommand,action:V2OperationRecoveryRequest.Action) async throws -> V2DirectRoomOperationResult {
        let recovery=try V2DirectRoomOperationRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(recovery),action:"operations/recover")
    }
    private func send(command:V2DirectRoomOperationCommand,body:Data,action:String) async throws -> V2DirectRoomOperationResult {
        let response = try await http.post("v2/direct-room-operations/\(action)", body: body, limit: 4_096)
        let identity=try command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(V2DirectRoomOperationResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: V2DirectRoomOperationResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw V2DirectRoomOperationValidationError.invalidReceipt }
        if case .processing(let proof)=result,!proof.validates(command:command) {
            throw V2DirectRoomOperationValidationError.invalidProof
        }
        return result
    }
}
