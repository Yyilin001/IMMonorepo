import Foundation
import HTTPTypes
import IMCore
import IMServerContracts
import IMServerHTTP
import Testing
import Vapor
import VaporTesting

struct FavoriteHTTPRouteTests {
    @Test("四个收藏接口绑定认证账号，创建请求只指定来源，分页携带稳定水位")
    func authenticatedFavoriteRoutes() async throws {
        let app = try Application(.testing)
        do {
            let auth = PushIntentRouteAuthenticator(), id = UUID()
            let store = FavoriteRouteStore(id: id)
            VaporFavoriteRoutes(authenticator: auth, store: store).register(on: app)
            let source = store.item.source
            let url = "api/me/favorites/\(id)"
            let headers: HTTPFields = [.authorization: "Bearer access-token",
                HTTPField.Name("X-IM-Device-ID")!: auth.device.rawValue, .contentType: "application/json"]
            try await app.testing { http in
                let write = try await http.send(.put, headers: headers, to: URI(string: url), beforeSend: {
                    try $0.content.encode(source, using: JSONEncoder())
                })
                #expect(write.status == .ok && write.headers[.cacheControl] == "no-store")
                #expect(try await write.content.decode(FavoriteSnapshot.self) == store.item)
                let read = try await http.send(.get, headers: headers, to: URI(string: url + "?accountID=other"))
                #expect(read.status == .ok && read.headers[.cacheControl] == "no-store")
                #expect(try await read.content.decode(FavoriteSnapshot.self) == store.item)
                let list = try await http.send(.get, headers: headers, to: "api/me/favorites")
                #expect(list.status == .ok && list.headers[.cacheControl] == "no-store")
                let page = try await list.content.decode(FavoritePage.self)
                let next = try #require(page.next)
                #expect(page.items == [store.item] && page.watermark == 17)
                let last = try await http.send(.get, headers: headers,
                    to: URI(string: "api/me/favorites?beforeMS=\(next.savedAtMS)&beforeID=\(next.id)&limit=1"))
                let lastPage = try await last.content.decode(FavoritePage.self)
                #expect(last.status == .ok && lastPage.items.isEmpty && lastPage.next == nil && lastPage.watermark == 17)
                let remove = try await http.send(.delete, headers: headers, to: URI(string: url))
                #expect(remove.status == .noContent && remove.headers[.cacheControl] == "no-store")
                #expect((try await remove.body.data() ?? Data()).isEmpty)
                #expect(await store.calls == [.create(auth.user, id, source), .read(auth.user, id),
                    .page(auth.user, nil, 50), .page(auth.user, next, 1), .remove(auth.user, id)])
            }
            try await app.shutdown()
        } catch { try? await app.shutdown(); throw error }
    }

    @Test("无有效凭据、非法收藏 ID、无效请求及不完整分页游标均不访问存储")
    func rejectsInvalidFavoriteRoutes() async throws {
        let app = try Application(.testing)
        do {
            let auth = PushIntentRouteAuthenticator(), id = UUID()
            let store = FavoriteRouteStore(id: id)
            VaporFavoriteRoutes(authenticator: auth, store: store).register(on: app)
            let headers: HTTPFields = [.authorization: "Bearer access-token",
                HTTPField.Name("X-IM-Device-ID")!: auth.device.rawValue, .contentType: "application/json"]
            try await app.testing { http in
                let resource = "api/me/favorites/\(id)"
                let routes: [(HTTPRequest.Method, String)] = [(.get,"api/me/favorites"),(.get,resource),(.delete,resource),(.put,resource)]
                for (method,path) in routes {
                    #expect(try await http.send(method, to: URI(string: path)).status == .unauthorized)
                }
                var wrong = headers
                wrong[.authorization] = "Bearer rejected"
                #expect(try await http.send(.get, headers: wrong, to: URI(string: resource)).status == .unauthorized)
                let invalid = try await http.send(.put, headers: headers, to: URI(string: resource),
                    beforeSend: { $0.body = .init(string: "{\"roomID\":\"missing-message-and-revision\"}") })
                #expect(invalid.status == .badRequest)
                #expect(try await http.send(.delete, headers: headers, to: "api/me/favorites/bad-id").status == .badRequest)
                for query in ["beforeMS=1","beforeID=\(id)","beforeMS=-1&beforeID=\(id)","beforeMS=42&beforeID=no",
                              "limit=0","limit=101","limit=NaN"] {
                    #expect(try await http.send(.get, headers: headers, to: URI(string: "api/me/favorites?" + query)).status == .badRequest)
                }
                #expect(await store.calls.isEmpty)
            }
            try await app.shutdown()
        } catch { try? await app.shutdown(); throw error }
    }

    @Test("收藏提交的失败原因保持可区分，私有状态不进入 HTTP 缓存")
    func favoriteErrorStatusCodes() async throws {
        let app = try Application(.testing)
        do {
            let auth = PushIntentRouteAuthenticator(), id = UUID()
            let store = FavoriteRouteStore(id: id)
            VaporFavoriteRoutes(authenticator: auth, store: store).register(on: app)
            let headers: HTTPFields = [.authorization: "Bearer access-token",
                HTTPField.Name("X-IM-Device-ID")!: auth.device.rawValue, .contentType: "application/json"]
            try await app.testing { http in
                let source = store.item.source
                let outcomes: [(FavoriteStoreError, HTTPResponse.Status)] = [
                    (.invalid, .badRequest), (.changed, .conflict), (.deleted,.gone),
                    (.unavailable,.notFound), (.tooLarge,.contentTooLarge)]
                for (error, expected) in outcomes {
                    await store.fail(error)
                    let response = try await http.send(.put, headers: headers, to: URI(string: "api/me/favorites/\(id)"),
                        beforeSend: { try $0.content.encode(source, using: JSONEncoder()) })
                    #expect(response.status == expected)
                    #expect(response.headers[.cacheControl] == "no-store")
                }
            }
            try await app.shutdown()
        } catch { try? await app.shutdown(); throw error }
    }
}

private actor FavoriteRouteStore: AccountFavoriteStore {
    enum Call: Equatable { case create(UserID, UUID, FavoriteSource), read(UserID, UUID), remove(UserID, UUID), page(UserID, FavoriteCursor?, Int) }
    let item: FavoriteSnapshot
    private(set) var calls: [Call] = []
    private var error: FavoriteStoreError?
    init(id: UUID) {
        item = .init(id: id, source: .init(roomID: .init(uuid: UUID()), messageID: .init(uuid: UUID()), revision: 2),
            senderName: "发送者", sourceName: "群聊", text: "test", entities: [], attachments: [], messageTimeMS: 3, savedAtMS: 4)
    }
    func fail(_ error: FavoriteStoreError) { self.error = error }
    func create(account: UserID, id: UUID, source: FavoriteSource) throws -> FavoriteSnapshot {
        calls.append(.create(account, id, source))
        if let error { throw error }
        return item
    }
    func read(account: UserID, id: UUID) -> FavoriteSnapshot { calls.append(.read(account, id)); return item }
    func remove(account: UserID, id: UUID) { calls.append(.remove(account, id)) }
    func page(account: UserID, before: FavoriteCursor?, limit: Int) -> FavoritePage {
        calls.append(.page(account, before, limit))
        return .init(items: before == nil ? [item] : [],
            next: before == nil ? .init(savedAtMS: item.savedAtMS, id: item.id) : nil, watermark: 17)
    }
}
