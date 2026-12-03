import Foundation
import IMV2Core

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public protocol V2FavoriteSnapshotClient: Sendable {
  func create(id: UUID, source: V2FavoriteSource) async throws -> V2FavoriteSnapshot
  func delete(id: UUID) async throws
}
public enum V2FavoriteSnapshotError: Error, Sendable {
  case unavailableSource, deleted, invalidResponse
}

public struct V2HTTPFavoriteSnapshotClient: V2FavoriteSnapshotClient {
  private let endpoint: URL
  private let credentials: any V2ClientMediaEdgeCredentialProvider
  private let transport: any V2ClientMediaEdgeHTTPTransport

  public init(
    baseURL: URL, credentials: any V2ClientMediaEdgeCredentialProvider,
    transport: any V2ClientMediaEdgeHTTPTransport
  ) throws {
    guard baseURL.scheme == "https", baseURL.host != nil, baseURL.user == nil,
      baseURL.password == nil, baseURL.fragment == nil, baseURL.query == nil
    else { throw V2HTTPFailure(kind: .invalidEndpoint, service: "accountAPI") }
    endpoint = baseURL.appending(path: "v2/me/favorites")
    self.credentials = credentials
    self.transport = transport
  }

  public func create(id: UUID, source: V2FavoriteSource) async throws -> V2FavoriteSnapshot {
    let data = try await send(
      "PUT", url: endpoint.appending(path: id.uuidString), body: JSONEncoder().encode(source))
    let value = try JSONDecoder().decode(V2FavoriteSnapshot.self, from: data)
    guard value.id == id, value.source == source else {
      throw V2FavoriteSnapshotError.invalidResponse
    }
    return value
  }

  public func delete(id: UUID) async throws {
    _ = try await send("DELETE", url: endpoint.appending(path: id.uuidString))
  }
  public func detail(id: UUID) async throws -> V2FavoriteSnapshot {
    let data = try await send("GET", url: endpoint.appending(path: id.uuidString))
    let value = try JSONDecoder().decode(V2FavoriteSnapshot.self, from: data)
    guard value.id == id else { throw V2FavoriteSnapshotError.invalidResponse }
    return value
  }
  public func list(before: V2FavoriteCursor? = nil) async throws -> V2FavoritePage {
    let url =
      before.map {
        endpoint.appending(queryItems: [
          .init(name: "beforeMS", value: String($0.savedAtMS)),
          .init(name: "beforeID", value: $0.id.uuidString),
        ])
      } ?? endpoint
    return try JSONDecoder().decode(V2FavoritePage.self, from: await send("GET", url: url))
  }
  private func send(_ method: String, url: URL, body: Data? = nil) async throws -> Data {
    let auth = try await credentials.mediaEdgeCredentials()
    guard !auth.accessToken.isEmpty,
      !auth.accessToken.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
    else { throw V2ClientMediaTransferError.authorizationUnavailable }
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
    request.httpMethod = method
    request.httpBody = body
    request.setValue("Bearer " + auth.accessToken, forHTTPHeaderField: "Authorization")
    request.setValue(auth.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    V2HTTPRequestDeadline.attach(auth.requestDeadline, to: &request)
    let (data, response) = try await transport.data(for: request)
    try Task.checkCancellation()
    if response.statusCode == 410 { throw V2FavoriteSnapshotError.deleted }
    if method == "PUT", [400, 403, 404, 409, 413, 422].contains(response.statusCode) {
      throw V2FavoriteSnapshotError.unavailableSource
    }
    guard response.statusCode == (method == "DELETE" ? 204 : 200) else {
      throw V2HTTPFailure.status(response, service: "accountAPI")
    }
    guard data.count <= 16 * 1024 * 1024, method == "DELETE" || V2HTTPContract.isJSON(response)
    else { throw V2FavoriteSnapshotError.invalidResponse }
    return data
  }
}

public actor V2FavoriteSnapshotService {
  private let store: GRDBV2LocalSyncStore
  private let client: any V2FavoriteSnapshotClient
  private var running = false
  public init(store: GRDBV2LocalSyncStore, client: any V2FavoriteSnapshotClient) {
    self.store = store
    self.client = client
  }
  @discardableResult public func create(roomID: RoomID, messageID: MessageID, revision: UInt64)
    async throws -> UUID
  {
    try await store.enqueueFavorite(.init(roomID: roomID, messageID: messageID, revision: revision))
  }
  public func delete(id: UUID) async throws { try await store.enqueueFavoriteDelete(id) }

  public func run() async {
    guard !running else { return }
    running = true
    defer { running = false }
    let scheduler = V2CommandRetryScheduler(
      schedule: .init(
        nextAttemptAt: { [store] in try await store.nextFavoriteAttempt() },
        updates: { [store] in await store.favoriteChanges() }),
      flush: { [self] in try await flushNext() })
    while !Task.isCancelled {
      do {
        try await scheduler.run()
        return
      } catch is CancellationError { return } catch { try? await Task.sleep(for: .seconds(2)) }
    }
  }
  func flushNext() async throws {
    guard let work = try await store.claimFavorite() else { return }
    do {
      if let source = work.source {
        let snapshot = try await client.create(id: work.id, source: source)
        try await store.settleFavorite(work, value: snapshot)
      } else {
        try await client.delete(id: work.id)
        try await store.settleFavorite(work, value: nil)
      }
    } catch V2FavoriteSnapshotError.deleted {
      try await store.settleFavorite(work, value: nil)
    } catch V2FavoriteSnapshotError.unavailableSource {
      try await store.retryFavorite(work, failed: true)
    } catch is CancellationError { throw CancellationError() } catch {
      try await store.retryFavorite(work, failed: false, retryAfter: (error as? V2HTTPFailure)?.retryAfter)
    }
  }
}
