import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

public protocol RoomResourceDirectoryReading: Sendable {
    func query(roomID: RoomID, query: RoomResourceQuery) async throws -> RoomResourcePage
}

public enum ClientResourceDirectoryError: Error, Equatable, Sendable {
    case invalidEndpoint, invalidResponse, authorizationUnavailable, notVisible, invalidCursor, unavailable
}

public struct HTTPRoomResourceDirectoryClient: RoomResourceDirectoryReading {
    private let baseURL: URL
    private let credentials: any ClientMediaEdgeCredentialProvider
    private let transport: any ClientMediaEdgeHTTPTransport
    public init(baseURL: URL, credentials: any ClientMediaEdgeCredentialProvider,
                transport: any ClientMediaEdgeHTTPTransport) throws {
        guard baseURL.scheme == "https", baseURL.host != nil, baseURL.user == nil, baseURL.password == nil,
              baseURL.query == nil, baseURL.fragment == nil else { throw ClientResourceDirectoryError.invalidEndpoint }
        self.baseURL = baseURL; self.credentials = credentials; self.transport = transport
    }

    public func query(roomID: RoomID, query: RoomResourceQuery) async throws -> RoomResourcePage {
        try Task.checkCancellation()
        let credential = try await credentials.mediaEdgeCredentials()
        try Task.checkCancellation()
        guard !credential.accessToken.isEmpty, !credential.accessToken.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw ClientResourceDirectoryError.authorizationUnavailable
        }
        let endpoint = baseURL.appendingPathComponent("api/rooms").appendingPathComponent(roomID.rawValue).appendingPathComponent("resources/query")
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"; request.httpBody = try JSONEncoder().encode(query)
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        HTTPRequestDeadline.attach(credential.requestDeadline, to: &request)
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        guard data.count <= 512 * 1_024 else { throw ClientResourceDirectoryError.invalidResponse }
        switch response.statusCode {
        case 200 where HTTPContract.isJSON(response): break
        case 401: throw ClientResourceDirectoryError.authorizationUnavailable
        case 403,404: throw ClientResourceDirectoryError.notVisible
        case 400: throw ClientResourceDirectoryError.invalidCursor
        case 429,500...599: throw ClientResourceDirectoryError.unavailable
        default: throw ClientResourceDirectoryError.invalidResponse
        }
        let page: RoomResourcePage
        do { page = try JSONDecoder().decode(RoomResourcePage.self, from: data) }
        catch { throw ClientResourceDirectoryError.invalidResponse }
        guard page.items.count <= query.limit,
              page.nextCursor.map({ $0 != query.cursor }) ?? true,
              page.items.allSatisfy({ item in
                  item.descriptor.key.home == .room(roomID) && item.descriptor.state == .ready
                  && query.category.includes(contentType: item.descriptor.contentType)
                  && (query.before.map({ item.createdAt < $0 }) ?? true)
                  && (query.after.map({ item.createdAt > $0 }) ?? true)
              }) else { throw ClientResourceDirectoryError.invalidResponse }
        return page
    }
}
