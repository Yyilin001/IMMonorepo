import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

public protocol NameOperationClient: Sendable {
    func contactSnapshot(owner: UserID, target: UserID) async throws -> ContactAliasSnapshot
    func groupSnapshot(actor: UserID, room: RoomID) async throws -> GroupNicknameSnapshot
    func submit(_ command: ContactAliasUpdateCommand) async throws -> ContactAliasUpdateReceipt
    func submit(_ command: GroupNicknameUpdateCommand) async throws -> GroupNicknameUpdateReceipt
    func recover(_ request: ContactAliasRecoveryRequest) async throws -> ContactAliasRecoveryResult
    func recover(_ request: GroupNicknameRecoveryRequest) async throws -> GroupNicknameRecoveryResult
}
public struct HTTPNameOperationClient: NameOperationClient, Sendable {
    private let endpoint: URL
    private let credentials: any ClientPushEndpointCredentialProvider
    private let transport: any ClientPushEndpointHTTPTransport
    public init(endpoint: URL, credentials: any ClientPushEndpointCredentialProvider, transport: any ClientPushEndpointHTTPTransport) throws {
        guard endpoint.scheme?.lowercased() == "https", endpoint.host != nil, endpoint.user == nil,
              endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil else { throw OwnProfileClientError.invalidEndpoint }
        self.endpoint = endpoint; self.credentials = credentials; self.transport = transport
    }
    private func path(_ target: NameTarget) -> URL {
        switch target {
        case .contact(let id): endpoint.appendingPathComponent("contact-aliases").appendingPathComponent(id.rawValue)
        case .group(let id): endpoint.appendingPathComponent("groups").appendingPathComponent(id.rawValue).appendingPathComponent("nickname")
        }
    }
    private func request<T: Decodable & Sendable>(_ url: URL, method: String, body: Data? = nil) async throws -> T {
        try Task.checkCancellation()
        let credential = try await credentials.pushEndpointCredentials()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = method; request.httpBody = body
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        HTTPRequestDeadline.attach(credential.requestDeadline, to: &request)
        let (data, response) = try await transport.data(for: request)
        guard response.statusCode == 200 else { throw HTTPFailure.status(response, service: "name-operations") }
        guard data.count <= 65_536, HTTPContract.isJSON(response), let value = try? JSONDecoder().decode(T.self, from: data) else { throw OwnProfileClientError.invalidResponse }
        return value
    }
    public func contactSnapshot(owner: UserID, target: UserID) async throws -> ContactAliasSnapshot {
        let value: ContactAliasSnapshot = try await request(path(.contact(target)), method: "GET")
        guard value.ownerUserID == owner, value.targetUserID == target else { throw OperationWorkError.identityConflict }
        return value
    }
    public func groupSnapshot(actor: UserID, room: RoomID) async throws -> GroupNicknameSnapshot {
        let value: GroupNicknameSnapshot = try await request(path(.group(room)), method: "GET")
        guard value.actorUserID == actor, value.roomID == room else { throw OperationWorkError.identityConflict }
        return value
    }
    public func submit(_ command: ContactAliasUpdateCommand) async throws -> ContactAliasUpdateReceipt {
        let result: ContactAliasUpdateReceipt = try await request(path(.contact(command.targetUserID)), method: "PUT", body: JSONEncoder().encode(command))
        try FrozenNameOperation.contact(command).validate(.contact(result)); return result
    }
    public func submit(_ command: GroupNicknameUpdateCommand) async throws -> GroupNicknameUpdateReceipt {
        let result: GroupNicknameUpdateReceipt = try await request(path(.group(command.roomID)), method: "PUT", body: JSONEncoder().encode(command))
        try FrozenNameOperation.group(command).validate(.group(result)); return result
    }
    public func recover(_ input: ContactAliasRecoveryRequest) async throws -> ContactAliasRecoveryResult {
        guard case .userPair(_, let target) = input.identity.scope else { throw OperationWorkError.invalidRecord }
        let result: ContactAliasRecoveryResult = try await request(path(.contact(target)).appendingPathComponent("operations/recover"), method: "POST", body: JSONEncoder().encode(input))
        if case .receipt(let r) = result { guard r.identity == input.identity, r.fingerprint == input.fingerprint else { throw OperationWorkError.identityConflict } }
        return result
    }
    public func recover(_ input: GroupNicknameRecoveryRequest) async throws -> GroupNicknameRecoveryResult {
        guard case .room(let room) = input.identity.scope else { throw OperationWorkError.invalidRecord }
        let result: GroupNicknameRecoveryResult = try await request(path(.group(room)).appendingPathComponent("operations/recover"), method: "POST", body: JSONEncoder().encode(input))
        if case .receipt(let r) = result { guard r.identity == input.identity, r.fingerprint == input.fingerprint else { throw OperationWorkError.identityConflict } }
        return result
    }
}
