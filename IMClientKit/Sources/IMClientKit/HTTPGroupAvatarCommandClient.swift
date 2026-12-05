import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

public protocol GroupAvatarCommandSubmitting: Sendable {
    /// The caller persists the command before submission and reuses it for recovery.
    func submitGroupAvatar(_ command: GroupAvatarCommand) async throws -> GroupAvatarCommandResponse
}

public protocol GroupAvatarOperationRecovering: Sendable {
    /// Only a response bound to the complete request proves a permanent outcome.
    func recoverGroupAvatar(_ request: GroupAvatarRecoveryRequest) async throws -> GroupAvatarRecoveryResponse
}

public enum GroupAvatarSubmissionError: Error, Equatable, Sendable {
    case authorizationUnavailable
    case authorizationDenied
    case outcomeUnknown
    case invalidResponse
    /// A status hint, not a closure proof. Resolve through the recovery endpoint.
    case operationClosed
    case throttled(retryAfter: TimeInterval)
}

/// Business commands carry only logical identities. Provider plans and upload
/// credentials belong to the separate resource transfer client.
public struct HTTPGroupAvatarCommandClient: GroupAvatarCommandSubmitting, GroupAvatarOperationRecovering {
    private let roomsEndpoint: URL
    private let actorUserID: UserID
    private let credentials: any ClientMediaEdgeCredentialProvider
    private let transport: any ClientMediaEdgeHTTPTransport

    public init(roomsEndpoint: URL, actorUserID: UserID, credentials: any ClientMediaEdgeCredentialProvider,
                transport: any ClientMediaEdgeHTTPTransport) throws {
        guard roomsEndpoint.scheme == "https", roomsEndpoint.host?.isEmpty == false,
              roomsEndpoint.user == nil, roomsEndpoint.password == nil, roomsEndpoint.fragment == nil,
              roomsEndpoint.query == nil, actorUserID.uuidValue != nil else { throw ClientMediaTransferError.invalidMediaEdgeEndpoint }
        self.roomsEndpoint = roomsEndpoint; self.actorUserID = actorUserID
        self.credentials = credentials; self.transport = transport
    }

    public func submitGroupAvatar(_ command: GroupAvatarCommand) async throws -> GroupAvatarCommandResponse {
        let endpoint = roomsEndpoint.appendingPathComponent(command.roomID.rawValue).appendingPathComponent("avatar")
        let (data, response, deviceID) = try await send(body: command, endpoint: endpoint)
        switch response.statusCode {
        case 200, 403, 409, 422: break
        case 410: throw GroupAvatarSubmissionError.operationClosed
        default: throw GroupAvatarSubmissionError.outcomeUnknown
        }
        guard data.count <= 16 * 1_024, HTTPContract.isJSON(response) else {
            throw GroupAvatarSubmissionError.invalidResponse
        }
        let value: GroupAvatarCommandResponse
        do { value = try JSONDecoder().decode(GroupAvatarCommandResponse.self, from: data) }
        catch {
            // A control-domain denial is deliberately not a room receipt.
            if response.statusCode == 403 { throw GroupAvatarSubmissionError.authorizationDenied }
            throw GroupAvatarSubmissionError.invalidResponse
        }
        guard value.actorUserID == actorUserID, value.deviceID == deviceID, value.command == command else {
            throw GroupAvatarSubmissionError.invalidResponse
        }
        let expectedStatus: Int
        switch value.outcome {
        case .committed: expectedStatus = 200
        case .revisionConflict, .idempotencyConflict: expectedStatus = 409
        case .resourceUnavailable: expectedStatus = 422
        case .forbidden: expectedStatus = 403
        }
        guard response.statusCode == expectedStatus else { throw GroupAvatarSubmissionError.invalidResponse }
        return value
    }

    public func recoverGroupAvatar(_ request: GroupAvatarRecoveryRequest) async throws -> GroupAvatarRecoveryResponse {
        let endpoint = roomsEndpoint.appendingPathComponent(request.command.roomID.rawValue)
            .appendingPathComponent("avatar").appendingPathComponent("recovery")
        let (data, response, deviceID) = try await send(body: request, endpoint: endpoint)
        if response.statusCode == 403 { throw GroupAvatarSubmissionError.authorizationDenied }
        guard response.statusCode == 200 else { throw GroupAvatarSubmissionError.outcomeUnknown }
        guard data.count <= 16 * 1_024, HTTPContract.isJSON(response) else { throw GroupAvatarSubmissionError.invalidResponse }
        let value: GroupAvatarRecoveryResponse
        do { value = try JSONDecoder().decode(GroupAvatarRecoveryResponse.self, from: data) }
        catch { throw GroupAvatarSubmissionError.invalidResponse }
        guard value.actorUserID == actorUserID, value.deviceID == deviceID, value.request == request else {
            throw GroupAvatarSubmissionError.invalidResponse
        }
        return value
    }

    private func send<Body: Encodable>(body: Body, endpoint: URL) async throws -> (Data, HTTPURLResponse, DeviceID) {
        try Task.checkCancellation()
        let identity = try await credentials.mediaEdgeCredentials()
        guard !identity.accessToken.isEmpty, identity.deviceID.uuidValue != nil,
              !identity.accessToken.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw GroupAvatarSubmissionError.authorizationUnavailable
        }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        request.httpBody = try encoder.encode(body)
        request.setValue("Bearer \(identity.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(identity.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        HTTPRequestDeadline.attach(identity.requestDeadline, to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let data: Data
        let response: HTTPURLResponse
        do { (data, response) = try await transport.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch let failure as HTTPFailure { throw failure }
        catch let error as AuthSessionError { throw error }
        catch { throw GroupAvatarSubmissionError.outcomeUnknown }
        // Even cancellation after send does not prove that the room did not commit.
        try Task.checkCancellation()
        switch response.statusCode {
        case 401: throw GroupAvatarSubmissionError.authorizationUnavailable
        case 429:
            let now = Date()
            let retry = RetryAfter.date(from: response.value(forHTTPHeaderField: "Retry-After"), now: now)
            throw GroupAvatarSubmissionError.throttled(retryAfter: retry.map { max(0,$0.timeIntervalSince(now)) } ?? 1)
        default: break
        }
        return (data, response, identity.deviceID)
    }
}
