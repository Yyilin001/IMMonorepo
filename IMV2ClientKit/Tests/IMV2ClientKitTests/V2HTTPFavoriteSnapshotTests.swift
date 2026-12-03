import Foundation
import IMV2Core
import Testing

@testable import IMV2ClientRuntime

@Suite("Favorite HTTP contract")
struct V2HTTPFavoriteSnapshotTests {
  private actor Endpoint: V2ClientMediaEdgeHTTPTransport, V2ClientMediaEdgeCredentialProvider {
    let response: Data
    let status: Int
    var requests: [URLRequest] = []
    init(_ response: Data = Data(), status: Int) {
      self.response = response
      self.status = status
    }
    func mediaEdgeCredentials() -> V2ClientMediaEdgeCredentials {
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
  private let source = V2FavoriteSource(
    roomID: RoomID(uuid: UUID()), messageID: MessageID(uuid: UUID()), revision: 2)
  @Test func creationSendsOnlyRevisionedSourceAndReplaysTheSameURL() async throws {
    let id = UUID()
    let value = V2FavoriteSnapshot(
      id: id, source: source, senderName: "Alice", sourceName: "Room", text: "captured",
      entities: [], attachments: [], messageTimeMS: 11, savedAtMS: 12)
    let endpoint = try Endpoint(JSONEncoder().encode(value), status: 200)
    let client = try V2HTTPFavoriteSnapshotClient(
      baseURL: base, credentials: endpoint, transport: endpoint)
    for _ in 0..<2 { #expect(try await client.create(id: id, source: source) == value) }
    #expect(try await client.detail(id: id) == value)
    let requests = await endpoint.requests
    #expect(requests.map(\.httpMethod) == ["PUT", "PUT", "GET"])
    for request in requests {
      #expect(request.url?.path == "/v2/me/favorites/\(id.uuidString)")
      #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer token")
      #expect(request.value(forHTTPHeaderField: "X-IM-Device-ID") != nil)
    }
    for request in requests.prefix(2) {
      let body = try #require(request.httpBody)
      let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
      #expect(Set(json.keys) == ["roomID", "messageID", "revision"])
      #expect(try JSONDecoder().decode(V2FavoriteSource.self, from: body) == source)
    }
  }
  @Test(arguments: [403, 404, 409, 410, 413, 503]) func failuresRemainDistinct(status: Int)
    async throws
  {
    let endpoint = Endpoint(status: status)
    let client = try V2HTTPFavoriteSnapshotClient(
      baseURL: base, credentials: endpoint, transport: endpoint)
    if status == 503 {
      await #expect(throws: V2HTTPFailure.self) {
        try await client.create(id: UUID(), source: source)
      }
    } else {
      do {
        _ = try await client.create(id: UUID(), source: source)
        Issue.record("unexpected success")
      } catch V2FavoriteSnapshotError.deleted {
        #expect(status == 410)
      } catch V2FavoriteSnapshotError.unavailableSource { #expect(status != 410) }
    }
  }
  @Test func pagingAndDeletingNeedOnlyAccountIdentity() async throws {
    let cursor = V2FavoriteCursor(savedAtMS: 41, id: UUID())
    let endpoint = try Endpoint(
      JSONEncoder().encode(V2FavoritePage(items: [], next: nil, watermark: 12)), status: 200)
    let client = try V2HTTPFavoriteSnapshotClient(
      baseURL: base, credentials: endpoint, transport: endpoint)
    #expect(try await client.list(before: cursor).watermark == 12)
    let req = try #require(await endpoint.requests.first)
    #expect(req.url?.path == "/v2/me/favorites")
    let args = URLComponents(url: try #require(req.url), resolvingAgainstBaseURL: false)?.queryItems
    #expect(args?.first(where: { $0.name == "beforeID" })?.value == cursor.id.uuidString)
    #expect(args?.first(where: { $0.name == "beforeMS" })?.value == "41")
    let removed = Endpoint(status: 204)
    try await V2HTTPFavoriteSnapshotClient(baseURL: base, credentials: removed, transport: removed)
      .delete(id: cursor.id)
    let deletion = try #require(await removed.requests.first)
    #expect(deletion.httpMethod == "DELETE")
    #expect(deletion.httpBody == nil && deletion.url?.query == nil)
  }
}
