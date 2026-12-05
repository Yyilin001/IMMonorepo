import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

public protocol OwnProfileManaging: Sendable {
    func currentProfile() async throws -> ProfileView
    func patchProfile(_ command: ProfileUpdateCommand) async throws -> ProfileUpdateResult
    func recoverProfile(_ request: ProfileOperationRecoveryRequest) async throws -> ProfileOperationRecoveryResult
}

public enum OwnProfileClientError: Error, Equatable, Sendable {
    case invalidEndpoint, authorizationUnavailable, authorizationDenied, invalidRequest
    case revisionConflict(ProfileRevision)
    case invalidResponse, networkFailure, serverStatus(Int)
}

/// One request per call; original receipt and current snapshot have distinct meanings.
public struct HTTPOwnProfileClient: OwnProfileManaging, Sendable {
    private let queries: QueryCoordinator<ProfileView>?
    private let queryScope: QueryScope?
    private let endpoint: URL
    private let credentials: any ClientPushEndpointCredentialProvider
    private let transport: any ClientPushEndpointHTTPTransport
    public init(endpoint: URL, credentials: any ClientPushEndpointCredentialProvider,
                transport: any ClientPushEndpointHTTPTransport = URLSessionPushEndpointHTTPTransport(),
                queries: QueryCoordinator<ProfileView>? = nil, queryScope: QueryScope? = nil) throws {
        guard endpoint.scheme?.lowercased() == "https", endpoint.host != nil,
              endpoint.user == nil, endpoint.password == nil, endpoint.fragment == nil else { throw OwnProfileClientError.invalidEndpoint }
        self.endpoint = endpoint; self.credentials = credentials; self.transport = transport
        self.queries = queries; self.queryScope = queryScope
    }
    public func currentProfile() async throws -> ProfileView {
        if let queries, let queryScope {
            return try await queries.query(.init(scope: queryScope, requestID: "own-profile:" + endpoint.absoluteString)) {
                try await self.readCurrentProfile()
            }
        }
        return try await readCurrentProfile()
    }
    private func readCurrentProfile() async throws -> ProfileView {
        let result = try await send(try await authenticatedRequest(method: "GET"), as: ProfileView.self)
        if let queryScope, result.userID.rawValue != queryScope.accountID { throw OwnProfileClientError.invalidResponse }
        return result
    }
    public func patchProfile(_ command: ProfileUpdateCommand) async throws -> ProfileUpdateResult {
        var request = try await authenticatedRequest(method: "PUT")
        request.httpBody = try JSONEncoder().encode(UpdateBody(command: command))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let result = try await send(request, as: ProfileUpdateResult.self)
        guard result.receipt.validates(actorUserID: command.actorUserID, operationID: command.operationID, fingerprint: command.fingerprint),
              result.currentSnapshot.map({ $0.userID == command.actorUserID }) ?? true else { throw OwnProfileClientError.invalidResponse }
        if case .committed(let revision, _) = result.receipt.outcome {
            guard revision > command.expectedRevision, result.currentSnapshot.map({ $0.revision >= revision }) ?? true else { throw OwnProfileClientError.invalidResponse }
        }
        return result
    }
    public func recoverProfile(_ input: ProfileOperationRecoveryRequest) async throws -> ProfileOperationRecoveryResult {
        var request = try await authenticatedRequest(method: "POST", url: endpoint.appendingPathComponent("operations/recover"))
        request.httpBody = try JSONEncoder().encode(RecoveryBody(operationID: input.operationID.rawValue, fingerprint: input.fingerprint, action: input.action))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let result = try await send(request, as: ProfileOperationRecoveryResult.self)
        if case .receipt(let receipt, let snapshot) = result {
            guard receipt.validates(actorUserID: input.actorUserID, operationID: input.operationID, fingerprint: input.fingerprint),
                  snapshot.map({ $0.userID == input.actorUserID }) ?? true else { throw OwnProfileClientError.invalidResponse }
        }
        return result
    }
    private func authenticatedRequest(method: String, url: URL? = nil) async throws -> URLRequest {
        try Task.checkCancellation()
        let credential: ClientPushEndpointCredentials
        do { credential = try await credentials.pushEndpointCredentials() }
        catch is CancellationError { throw CancellationError() } catch let failure as HTTPFailure { throw failure } catch { throw OwnProfileClientError.authorizationUnavailable }
        var request = URLRequest(url: url ?? endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        HTTPRequestDeadline.attach(credential.requestDeadline, to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        return request
    }
    private func send<Value: Decodable>(_ request: URLRequest, as: Value.Type) async throws -> Value {
        let data: Data; let response: HTTPURLResponse
        do { (data, response) = try await transport.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch let error as HTTPFailure { throw error }
        catch let error as URLError { throw HTTPFailure(kind: .transport, service: "profile", urlErrorCode: error.code.rawValue) }
        catch { throw HTTPFailure(kind: .transport, service: "profile") }
        if response.statusCode == 401 { throw OwnProfileClientError.authorizationUnavailable }
        if response.statusCode == 403 { throw OwnProfileClientError.authorizationDenied }
        guard response.statusCode == 200 else { throw HTTPFailure.status(response, service: "profile") }
        guard HTTPContract.isJSON(response), let body = try? JSONDecoder().decode(Value.self, from: data) else { throw OwnProfileClientError.invalidResponse }
        return body
    }
}
private struct UpdateBody: Encodable {
    let operationID: String
    let expectedRevision: UInt64
    let patch: ProfilePatch
    let deadline: UInt64
    init(command: ProfileUpdateCommand) {
        operationID = command.operationID.rawValue; expectedRevision = command.expectedRevision.rawValue
        patch = command.patch; deadline = command.firstSubmissionDeadlineMilliseconds
    }
    enum CodingKeys: String, CodingKey {
        case operationID = "operation_id", expectedRevision = "expected_revision", patch
        case deadline = "first_submission_deadline_ms"
    }
}
private struct RecoveryBody: Encodable {
    let operationID: String
    let fingerprint: OperationFingerprint
    let action: OperationRecoveryRequest.Action
    enum CodingKeys: String, CodingKey { case operationID = "operation_id", fingerprint, action }
}
