import Foundation
import IMCore

public protocol DirectRoomOperationClient:Sendable {
    func submit(_ command:DirectRoomOperationCommand) async throws -> DirectRoomOperationResult
    func recover(_ command:DirectRoomOperationCommand,action:OperationRecoveryRequest.Action) async throws -> DirectRoomOperationResult
}
public struct HTTPDirectRoomOperationClient:DirectRoomOperationClient {
    private let http: AccountOperationHTTP
    public init(baseURL:URL,credentials:any ClientMediaEdgeCredentialProvider,transport:any ClientMediaEdgeHTTPTransport) throws {
        http = try AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func submit(_ command:DirectRoomOperationCommand) async throws -> DirectRoomOperationResult {
        try await send(command:command,body:JSONEncoder().encode(command),action:"submit")
    }
    public func recover(_ command:DirectRoomOperationCommand,action:OperationRecoveryRequest.Action) async throws -> DirectRoomOperationResult {
        let recovery=try DirectRoomOperationRecoveryRequest(identity:command.identity,fingerprint:command.fingerprint,action:action)
        return try await send(command:command,body:JSONEncoder().encode(recovery),action:"operations/recover")
    }
    private func send(command:DirectRoomOperationCommand,body:Data,action:String) async throws -> DirectRoomOperationResult {
        let response = try await http.post("api/direct-room-operations/\(action)", body: body, limit: 4_096)
        let identity=try command.identity,fingerprint=try command.fingerprint
        let result = try response.operation(DirectRoomOperationResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: DirectRoomOperationResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(command:command) { throw DirectRoomOperationValidationError.invalidReceipt }
        if case .processing(let proof)=result,!proof.validates(command:command) {
            throw DirectRoomOperationValidationError.invalidProof
        }
        return result
    }
}
