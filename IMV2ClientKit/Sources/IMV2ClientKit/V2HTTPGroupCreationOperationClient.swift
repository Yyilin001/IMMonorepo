import Foundation
import IMV2Core

public protocol V2GroupCreationOperationClient:Sendable {
    func begin(_ intent:V2GroupCreationIntent) async throws -> V2GroupCreationOperationResult
    func append(_ page:V2GroupCreationAppendRequest) async throws -> V2GroupCreationOperationResult
    func finalize(_ intent:V2GroupCreationIntent) async throws -> V2GroupCreationOperationResult
    func recover(_ intent:V2GroupCreationIntent,action:V2OperationRecoveryRequest.Action) async throws -> V2GroupCreationOperationResult
}
public struct V2HTTPGroupCreationOperationClient:V2GroupCreationOperationClient {
    private let http: V2AccountOperationHTTP
    public init(baseURL:URL,credentials:any V2ClientMediaEdgeCredentialProvider,transport:any V2ClientMediaEdgeHTTPTransport) throws {
        http = try V2AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func begin(_ intent:V2GroupCreationIntent) async throws -> V2GroupCreationOperationResult {
        try await send(intent:intent,body:JSONEncoder().encode(intent),action:"begin")
    }
    public func append(_ page:V2GroupCreationAppendRequest) async throws -> V2GroupCreationOperationResult {
        try await send(intent:page.intent,body:JSONEncoder().encode(page),action:"append")
    }
    public func finalize(_ intent:V2GroupCreationIntent) async throws -> V2GroupCreationOperationResult {
        try await send(intent:intent,body:JSONEncoder().encode(intent),action:"finalize")
    }
    public func recover(_ intent:V2GroupCreationIntent,action:V2OperationRecoveryRequest.Action) async throws -> V2GroupCreationOperationResult {
        try await send(intent:intent,body:JSONEncoder().encode(V2GroupCreationRecoveryRequest(intent:intent,action:action)),action:"operations/recover")
    }
    private func send(intent:V2GroupCreationIntent,body:Data,action:String) async throws -> V2GroupCreationOperationResult {
        let response = try await http.post("v2/group-creation-operations/\(action)", body: body, limit: action == "append" ? 32_768 : 4_096)
        let identity=intent.identity,fingerprint=try intent.fingerprint
        let result = try response.operation(V2GroupCreationOperationResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: V2GroupCreationOperationResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(intent:intent) { throw V2GroupCreationValidationError.invalidReceipt }
        if case .progress(let progress)=result {
            guard progress.identity==identity,progress.fingerprint==fingerprint,progress.roomID.uuidValue != nil,
                (0...intent.initialMemberCount).contains(progress.acceptedMemberCount),
                progress.phase != .finalizing || progress.acceptedMemberCount==intent.initialMemberCount else { throw V2GroupCreationValidationError.invalidProgress }
        }
        return result
    }
}
