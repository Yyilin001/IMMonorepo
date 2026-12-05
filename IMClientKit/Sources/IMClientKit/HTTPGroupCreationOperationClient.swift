import Foundation
import IMCore

public protocol GroupCreationOperationClient:Sendable {
    func begin(_ intent:GroupCreationIntent) async throws -> GroupCreationOperationResult
    func append(_ page:GroupCreationAppendRequest) async throws -> GroupCreationOperationResult
    func finalize(_ intent:GroupCreationIntent) async throws -> GroupCreationOperationResult
    func recover(_ intent:GroupCreationIntent,action:OperationRecoveryRequest.Action) async throws -> GroupCreationOperationResult
}
public struct HTTPGroupCreationOperationClient:GroupCreationOperationClient {
    private let http: AccountOperationHTTP
    public init(baseURL:URL,credentials:any ClientMediaEdgeCredentialProvider,transport:any ClientMediaEdgeHTTPTransport) throws {
        http = try AccountOperationHTTP(baseURL: baseURL, credentials: credentials, transport: transport)
    }
    public func begin(_ intent:GroupCreationIntent) async throws -> GroupCreationOperationResult {
        try await send(intent:intent,body:JSONEncoder().encode(intent),action:"begin")
    }
    public func append(_ page:GroupCreationAppendRequest) async throws -> GroupCreationOperationResult {
        try await send(intent:page.intent,body:JSONEncoder().encode(page),action:"append")
    }
    public func finalize(_ intent:GroupCreationIntent) async throws -> GroupCreationOperationResult {
        try await send(intent:intent,body:JSONEncoder().encode(intent),action:"finalize")
    }
    public func recover(_ intent:GroupCreationIntent,action:OperationRecoveryRequest.Action) async throws -> GroupCreationOperationResult {
        try await send(intent:intent,body:JSONEncoder().encode(GroupCreationRecoveryRequest(intent:intent,action:action)),action:"operations/recover")
    }
    private func send(intent:GroupCreationIntent,body:Data,action:String) async throws -> GroupCreationOperationResult {
        let response = try await http.post("api/group-creation-operations/\(action)", body: body, limit: action == "append" ? 32_768 : 4_096)
        let identity=intent.identity,fingerprint=try intent.fingerprint
        let result = try response.operation(GroupCreationOperationResult.self, identity: identity, fingerprint: fingerprint,
            retryHint: { if case .deferred(let hint) = $0 { hint } else { nil } }, deferred: GroupCreationOperationResult.deferred)
        if case .receipt(let receipt)=result,!receipt.validates(intent:intent) { throw GroupCreationValidationError.invalidReceipt }
        if case .progress(let progress)=result {
            guard progress.identity==identity,progress.fingerprint==fingerprint,progress.roomID.uuidValue != nil,
                (0...intent.initialMemberCount).contains(progress.acceptedMemberCount),
                progress.phase != .finalizing || progress.acceptedMemberCount==intent.initialMemberCount else { throw GroupCreationValidationError.invalidProgress }
        }
        return result
    }
}
