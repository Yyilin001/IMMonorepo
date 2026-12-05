import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

public protocol GroupAvatarPresentationReading: Sendable {
    func readGroupAvatar(roomID: RoomID) async throws -> GroupAvatarPresentation
}
public enum GroupAvatarReadError: Error, Equatable, Sendable {
    case forbidden, unavailable, invalidResponse, throttled(retryAfter: TimeInterval)
}

/// Uses only the account API and portable resource plans. No provider SDK or persistent capability cache.
public struct HTTPGroupAvatarPresentationClient: GroupAvatarPresentationReading {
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
    public func readGroupAvatar(roomID: RoomID) async throws -> GroupAvatarPresentation {
        try Task.checkCancellation()
        guard roomID.uuidValue != nil else { throw GroupAvatarReadError.invalidResponse }
        let identity = try await credentials.mediaEdgeCredentials()
        guard !identity.accessToken.isEmpty, identity.deviceID.uuidValue != nil,
              !identity.accessToken.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw ClientMediaTransferError.authorizationUnavailable
        }
        let endpoint = roomsEndpoint.appendingPathComponent(roomID.rawValue).appendingPathComponent("avatar")
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("Bearer \(identity.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(identity.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        HTTPRequestDeadline.attach(identity.requestDeadline, to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        switch response.statusCode {
        case 200: break
        case 401: throw ClientMediaTransferError.authorizationUnavailable
        case 403: throw GroupAvatarReadError.forbidden
        case 429:
            let delay = RetryAfter.delay(from: response.value(forHTTPHeaderField: "Retry-After"))
            throw GroupAvatarReadError.throttled(retryAfter: delay)
        default: throw GroupAvatarReadError.unavailable
        }
        guard HTTPContract.isJSON(response), data.count <= 64 * 1_024 else { throw GroupAvatarReadError.invalidResponse }
        let value: GroupAvatarPresentation
        do { value = try JSONDecoder().decode(GroupAvatarPresentation.self, from: data) }
        catch { throw GroupAvatarReadError.invalidResponse }
        guard value.actorUserID == actorUserID, value.deviceID == identity.deviceID, value.state.roomID == roomID else {
            throw GroupAvatarReadError.invalidResponse
        }
        if let plan = value.avatar?.plan {
            guard !plan.url.absoluteString.contains(identity.accessToken),
                  !plan.headers.contains(where: { $0.value.contains(identity.accessToken) }) else {
                throw ClientMediaTransferError.invalidTarget
            }
        }
        return value
    }
}
