import IMServerApplication
import IMServerContracts
import HTTPTypes
import Foundation
import IMCore
import IMServerInfrastructure
import IMServerHTTP
import Testing
import Vapor
import VaporTesting

@Suite("Vapor media edge routes")
struct VaporMediaEdgeRoutesTests {
    @Test("route authenticates the device and emits an ephemeral no-store JSON target")
    func routeAuthenticatesAndReturnsTarget() async throws {
        try await withApp { app in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let mediaID = try MediaID("media")
            let sessionID = try MediaDownloadSessionID("session")
            let mediaStore = RouteMediaStore(grant: .init(mediaID: mediaID, downloadSessionID: sessionID, expiresAt: now.addingTimeInterval(30)))
            let sessionStore = RouteSessionStore(claim: .init(mediaID: mediaID, downloadSessionID: sessionID, expiresAt: now.addingTimeInterval(30), claimToken: UUID()))
            let target = try resourceDownloadTestPlan(
                url: try #require(URL(string: "https://provider.invalid/object")),
                headers: ["x-oss-meta-provider": "opaque"],
                expiresAt: now.addingTimeInterval(20),
                expectedByteCount: 5
            )
            let edge = try MediaEdgeDownloadService(
                media: .init(store: mediaStore, downloadLimits: try .init(grantLifetime: 30), now: { now }),
                providerSessions: .init(store: sessionStore, provider: RouteProvider(target: target), now: { now })
            )
            VaporMediaEdgeRoutes(
                authenticator: RouteAuthenticator(result: .success(try .init("user"))),
                handler: .init(edge: edge)
            ).register(on: app)

            try await app.testing { client in
                let response = try await client.send(.get, headers: [
                .authorization: "Bearer access-token",
                HTTPField.Name("X-IM-Device-ID")!: "device",
            ], to: "api/media/media")
                #expect(response.status == .ok)
                #expect(response.headers[.cacheControl] == "no-store")
                #expect(response.headers[.pragma] == "no-cache")
                var envelope: MediaDownloadTargetEnvelope?
                envelope = try await response.content.decode(MediaDownloadTargetEnvelope.self)
                guard let envelope else {
                    Issue.record("media edge did not return a decodable target envelope")
                    return
                }
                #expect(envelope.plan.url.absoluteString == "https://provider.invalid/object")
                #expect(envelope.plan.expectedByteCount == 5)
            }
            #expect(await mediaStore.requests() == [mediaID])
            #expect(await sessionStore.completions() == [sessionID])
        }
    }

    @Test("message location query is validated before owner resolution", arguments: ["valid", "room-only", "message-only", "malformed"])
    func validatesMessageQuery(scenario: String) async throws {
        try await withApp { app in
            let room = RoomID(uuid: UUID()), message = MessageID(uuid: UUID())
            let resolver = ScopedRouteResolver()
            VaporMediaEdgeRoutes(
                authenticator: RouteAuthenticator(result: .success(try .init("user"))),
                handler: .init(resolver: resolver)
            ).register(on: app)
            let query: String
            switch scenario {
            case "room-only": query = "room_id=\(room.rawValue)"
            case "message-only": query = "message_id=\(message.rawValue)"
            case "malformed": query = "room_id=invalid&message_id=\(message.rawValue)"
            default: query = "room_id=\(room.rawValue.lowercased())&message_id=\(message.rawValue.lowercased())"
            }
            try await app.testing { client in
                let response = try await client.send(.get, headers: [
                .authorization: "Bearer access-token", HTTPField.Name("X-IM-Device-ID")!: "device",
            ], to: URI(string: "api/media/media?\(query)"))
                #expect(response.status == (scenario == "valid" ? .ok : .badRequest))
            }
            #expect(await resolver.locations == (scenario == "valid" ? [.init(roomID: room, messageID: message)] : []))
        }
    }

    @Test("missing or invalid authentication is rejected before the media handler")
    func routeRejectsUnauthenticatedRequest() async throws {
        try await withApp { app in
            let edge = try MediaEdgeDownloadService(
                media: .init(store: UnusedMediaStore()),
                providerSessions: .init(store: UnusedSessionStore(), provider: UnusedProvider())
            )
            VaporMediaEdgeRoutes(
                authenticator: RouteAuthenticator(result: .failure(RouteAuthenticationFailure.unauthenticated)),
                handler: .init(edge: edge)
            ).register(on: app)

            try await app.testing { client in
                let response = try await client.send(.get, to: "api/media/media")
                #expect(response.status == .unauthorized)
            }
            try await app.testing { client in
                let response = try await client.send(.get, headers: [
                .authorization: "Bearer invalid",
                HTTPField.Name("X-IM-Device-ID")!: "device",
            ], to: "api/media/media")
                #expect(response.status == .unauthorized)
            }
        }
    }

    @Test("authorization denial is an opaque not-found response")
    func routeDoesNotExposeMediaAuthorizationFailure() async throws {
        try await withApp { app in
            let edge = try MediaEdgeDownloadService(
                media: .init(store: DenyingMediaStore()),
                providerSessions: .init(store: UnusedSessionStore(), provider: UnusedProvider())
            )
            VaporMediaEdgeRoutes(
                authenticator: RouteAuthenticator(result: .success(try .init("user"))),
                handler: .init(edge: edge)
            ).register(on: app)

            try await app.testing { client in
                let response = try await client.send(.get, headers: [
                .authorization: "Bearer access-token",
                HTTPField.Name("X-IM-Device-ID")!: "device",
            ], to: "api/media/media")
                #expect(response.status == .notFound)
            }
        }
    }

    @Test("provider issuance failures are a retryable unavailable response")
    func routeDoesNotExposeProviderFailure() async throws {
        try await withApp { app in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let mediaID = try MediaID("media")
            let sessionID = try MediaDownloadSessionID("session")
            let edge = try MediaEdgeDownloadService(
                media: .init(
                    store: RouteMediaStore(grant: .init(mediaID: mediaID, downloadSessionID: sessionID, expiresAt: now.addingTimeInterval(30))),
                    downloadLimits: try .init(grantLifetime: 30),
                    now: { now }
                ),
                providerSessions: .init(
                    store: RouteSessionStore(claim: .init(mediaID: mediaID, downloadSessionID: sessionID, expiresAt: now.addingTimeInterval(30), claimToken: UUID())),
                    provider: InsecureRouteProvider(),
                    now: { now }
                )
            )
            VaporMediaEdgeRoutes(
                authenticator: RouteAuthenticator(result: .success(try .init("user"))),
                handler: .init(edge: edge)
            ).register(on: app)

            try await app.testing { client in
                let response = try await client.send(.get, headers: [
                .authorization: "Bearer access-token",
                HTTPField.Name("X-IM-Device-ID")!: "device",
            ], to: "api/media/media")
                #expect(response.status == .serviceUnavailable)
            }
        }
    }
}

private actor RouteMediaStore: MediaStore {
    private let grant: MediaDownloadGrant
    private var received: [MediaID] = []
    init(grant: MediaDownloadGrant) { self.grant = grant }
    func requestDownload(requesterUserID _: UserID, deviceID _: DeviceID, mediaID: MediaID, expiresAt _: Date, now _: Date) -> MediaDownloadGrant { received.append(mediaID); return grant }
    func requests() -> [MediaID] { received }
}

private actor RouteSessionStore: MediaDownloadSessionStore {
    private let claim: ClaimedMediaDownload
    private var completed: [MediaDownloadSessionID] = []
    init(claim: ClaimedMediaDownload) { self.claim = claim }
    func claimDownload(requesterUserID _: UserID, deviceID _: DeviceID, downloadSessionID _: MediaDownloadSessionID, now _: Date, leaseDuration _: TimeInterval) -> ClaimedMediaDownload { claim }
    func completeDownload(_ claim: ClaimedMediaDownload, now _: Date) { completed.append(claim.downloadSessionID) }
    func releaseDownload(_: ClaimedMediaDownload) {}
    func completions() -> [MediaDownloadSessionID] { completed }
}

private struct RouteProvider: MediaObjectProvider {
    let target: ResourceTransferPlan
    func issueDownloadTarget(mediaID _: MediaID, expiresAt _: Date) -> ResourceTransferPlan { target }
}

private struct InsecureRouteProvider: MediaObjectProvider {
    func issueDownloadTarget(mediaID _: MediaID, expiresAt: Date) throws -> ResourceTransferPlan {
        try resourceDownloadTestPlan(url: URL(string: "http://provider.invalid/object")!, expiresAt: expiresAt)
    }
}

private struct RouteAuthenticator: GatewayAuthenticator {
    let result: Result<UserID, Error>
    func authenticateSession(accessToken _: String, deviceID _: DeviceID) throws -> GatewayAuthentication {
        .init(userID: try result.get(), expiresAt: nil)
    }
}

private typealias RouteAuthenticationFailure = GatewayAuthenticationError

private actor UnusedMediaStore: MediaStore {
    func requestDownload(requesterUserID _: UserID, deviceID _: DeviceID, mediaID _: MediaID, expiresAt _: Date, now _: Date) -> MediaDownloadGrant { fatalError("unused") }
}

private actor DenyingMediaStore: MediaStore {
    func requestDownload(requesterUserID _: UserID, deviceID _: DeviceID, mediaID _: MediaID, expiresAt _: Date, now _: Date) throws -> MediaDownloadGrant { throw MediaStoreError.downloadNotAuthorized }
}

private actor UnusedSessionStore: MediaDownloadSessionStore {
    func claimDownload(requesterUserID _: UserID, deviceID _: DeviceID, downloadSessionID _: MediaDownloadSessionID, now _: Date, leaseDuration _: TimeInterval) -> ClaimedMediaDownload { fatalError("unused") }
    func completeDownload(_: ClaimedMediaDownload, now _: Date) {}
    func releaseDownload(_: ClaimedMediaDownload) {}
}

private struct UnusedProvider: MediaObjectProvider {
    func issueDownloadTarget(mediaID _: MediaID, expiresAt _: Date) -> ResourceTransferPlan { fatalError("unused") }
}

private actor ScopedRouteResolver: MediaDownloadTargetResolving {
    private(set) var locations: [MediaMessageLocation] = []
    func downloadTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation?) throws -> ResourceTransferPlan {
        guard let message else { throw MediaEdgeHTTPHandlerError.invalidMessageLocation }
        locations.append(message)
        return try resourceDownloadTestPlan(url: URL(string: "https://provider.invalid/object")!, expiresAt: .now.addingTimeInterval(60))
    }
}
