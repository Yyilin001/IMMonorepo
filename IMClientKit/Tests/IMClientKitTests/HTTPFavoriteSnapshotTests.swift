import Foundation
import IMCore
import Testing

@testable import IMClientRuntime

@Suite("Favorite HTTP contract")
struct HTTPFavoriteSnapshotTests {
  private actor Endpoint: ClientMediaEdgeHTTPTransport, ClientMediaEdgeCredentialProvider {
    let response: Data
    let status: Int
    var requests: [URLRequest] = []
    init(_ response: Data = Data(), status: Int) {
      self.response = response
      self.status = status
    }
    func mediaEdgeCredentials() -> ClientMediaEdgeCredentials {
      .init(accessToken: "token", deviceID: DeviceID(uuid: UUID()))
    }
    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
      requests.append(request)
      let url = try #require(request.url)
      return (
        response,
        try #require(
          HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]))
      )
    }
  }
  private let base = URL(string: "https://account.example.test")!
  private let source = FavoriteSource(
    roomID: RoomID(uuid: UUID()), messageID: MessageID(uuid: UUID()), revision: 2)
  @Test func creationSendsOnlyRevisionedSourceAndReplaysTheSameURL() async throws {
    let id = UUID()
    let value = FavoriteSnapshot(
      id: id, source: source, senderName: "Alice", sourceName: "Room", text: "captured",
      entities: [], attachments: [], messageTimeMS: 11, savedAtMS: 12)
    let endpoint = try Endpoint(JSONEncoder().encode(value), status: 200)
    let client = try HTTPFavoriteSnapshotClient(
      baseURL: base, credentials: endpoint, transport: endpoint)
    for _ in 0..<2 { #expect(try await client.create(id: id, source: source) == value) }
    #expect(try await client.detail(id: id) == value)
    let requests = await endpoint.requests
    #expect(requests.map(\.httpMethod) == ["PUT", "PUT", "GET"])
    for request in requests {
      #expect(request.url?.path == "/api/me/favorites/\(id.uuidString)")
      #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer token")
      #expect(request.value(forHTTPHeaderField: "X-IM-Device-ID") != nil)
    }
    for request in requests.prefix(2) {
      let body = try #require(request.httpBody)
      let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
      #expect(Set(json.keys) == ["roomID", "messageID", "revision"])
      #expect(try JSONDecoder().decode(FavoriteSource.self, from: body) == source)
    }
  }
  @Test(arguments: [403, 404, 409, 410, 413, 503]) func failuresRemainDistinct(status: Int)
    async throws
  {
    let endpoint = Endpoint(status: status)
    let client = try HTTPFavoriteSnapshotClient(
      baseURL: base, credentials: endpoint, transport: endpoint)
    if status == 503 {
      await #expect(throws: HTTPFailure.self) {
        try await client.create(id: UUID(), source: source)
      }
    } else {
      do {
        _ = try await client.create(id: UUID(), source: source)
        Issue.record("unexpected success")
      } catch FavoriteSnapshotError.deleted {
        #expect(status == 410)
      } catch FavoriteSnapshotError.unavailableSource { #expect(status != 410) }
    }
  }
  @Test func pagingAndDeletingNeedOnlyAccountIdentity() async throws {
    let cursor = FavoriteCursor(savedAtMS: 41, id: UUID())
    let endpoint = try Endpoint(
      JSONEncoder().encode(FavoritePage(items: [], next: nil, watermark: 12)), status: 200)
    let client = try HTTPFavoriteSnapshotClient(
      baseURL: base, credentials: endpoint, transport: endpoint)
    #expect(try await client.list(before: cursor).watermark == 12)
    let req = try #require(await endpoint.requests.first)
    #expect(req.url?.path == "/api/me/favorites")
    let args = URLComponents(url: try #require(req.url), resolvingAgainstBaseURL: false)?.queryItems
    #expect(args?.first(where: { $0.name == "beforeID" })?.value == cursor.id.uuidString)
    #expect(args?.first(where: { $0.name == "beforeMS" })?.value == "41")
    let removed = Endpoint(status: 204)
    try await HTTPFavoriteSnapshotClient(baseURL: base, credentials: removed, transport: removed)
      .delete(id: cursor.id)
    let deletion = try #require(await removed.requests.first)
    #expect(deletion.httpMethod == "DELETE")
    #expect(deletion.httpBody == nil && deletion.url?.query == nil)
  }
}
