import IMServerContracts
import HTTPTypes
import Foundation
import IMCore
import IMServerInfrastructure
@testable import IMServerHTTP
import Testing
import Vapor
import VaporTesting

@Suite("authenticated account middleware")
struct AuthenticatedAccountMiddlewareTests {
    @Test("authentication distinguishes credential rejection from dependency failure")
    func mapsAuthenticationFailures() async throws {
        for fixture in [
            (AccountAuthenticationFixture.rejected, HTTPResponse.Status.unauthorized),
            (.unavailable, .serviceUnavailable),
        ] {
            let app = try await Application(.testing)
            defer { Task { try? await app.shutdown() } }
            RedactedHTTPMiddlewareConfiguration.install(on: app)
            let routes = app.grouped(AuthenticatedAccountMiddleware(
                authenticator: AccountAuthenticationFake(fixture: fixture.0)
            ))
            routes.get("api", "profile", "me") { _ in "unreachable" }

            try await app.testing { client in
                let response = try await client.send(.get, to: "api/profile/me", beforeSend: authenticatedHeaders)
                #expect(response.status == fixture.1)
                #expect(response.headers[.cacheControl] == "no-store")
            }
        }
    }

    @Test("authenticated batch and mutation endpoints consume weighted scoped budgets")
    func chargesEndpointCosts() async throws {
        try await withApp { app in
            let limiter = AccountRateLimitRecorder(result: .allowed)
            let routes = app
                .grouped(AuthenticatedAccountMiddleware(
                    authenticator: AccountAuthenticationFake(fixture: .accepted)
                ))
                .grouped(AuthenticatedAccountRateLimitMiddleware(limiter: limiter))
            routes.put("api", "profile", "me") { _ in Response(status: .ok) }
            routes.post("api","rooms",":roomID","personal-preferences","operations","recover") { _ in Response(status:.ok) }
            routes.post("api", "profile", "me", "operations", "recover") { _ in Response(status:.ok) }
            routes.get("api", "profile-presentations", "contact-aliases") { _ in Response(status: .ok) }
            routes.post("api", "profile-presentations", "contact-aliases", ":target", "operations", "recover") { _ in Response(status: .ok) }
            routes.post("api", "profile-presentations", "groups", ":room", "nickname", "operations", "recover") { _ in Response(status: .ok) }
            routes.post("api", "resource-uploads") { _ in Response(status: .ok) }
            routes.post("api", "resource-imports") { _ in Response(status: .ok) }
            routes.get("api", "resource-downloads", ":mediaID") { _ in Response(status: .ok) }
            routes.get("api", "resource-bytes", ":placementID") { _ in Response(status: .ok) }
            routes.post("api", "rooms", ":roomID", "resources", "query") { _ in Response(status: .ok) }
            routes.post("api", "group-creation-operations", "begin") { _ in Response(status: .ok) }
            routes.get("api", "devices") { _ in Response(status: .ok) }
            routes.get("api", "public-identities", "resolve") { _ in Response(status: .ok) }
            routes.get("api", "push-endpoint", "session") { _ in Response(status: .ok) }
            routes.post("api", "push-endpoint", "session") { _ in Response(status: .ok) }
            routes.put("api", "push-endpoint", "intent") { _ in Response(status: .ok) }

            for (method, path) in [
                (HTTPRequest.Method.put, "api/profile/me"),
                (.post, "api/profile/me/operations/recover"),
                (.post,"api/rooms/00000000-0000-0000-0000-000000000001/personal-preferences/operations/recover"),
                (.get, "api/profile-presentations/contact-aliases?limit=500"),
                (.post, "api/profile-presentations/contact-aliases/00000000-0000-0000-0000-000000000002/operations/recover"),
                (.post, "api/profile-presentations/groups/00000000-0000-0000-0000-000000000001/nickname/operations/recover"),
                (.post, "api/resource-uploads"),
                (.post, "api/resource-imports"),
                (.get, "api/resource-downloads/00000000-0000-0000-0000-000000000004"),
                (.get, "api/resource-bytes/00000000-0000-0000-0000-000000000003"),
                (.post, "api/rooms/00000000-0000-0000-0000-000000000001/resources/query"),
                (.post, "api/group-creation-operations/begin"),
                (.get, "api/devices?page_size=100"),
                (.get, "api/public-identities/resolve?handle=alice"),
                (.get, "api/push-endpoint/session"),
                (.post, "api/push-endpoint/session"),
                (.put, "api/push-endpoint/intent"),
            ] {
                try await app.testing { client in
                    let response = try await client.send(method, to: URI(string: path), beforeSend: authenticatedHeaders)
                    #expect(response.status == .ok)
                }
            }
            let charges = await limiter.charges()
            #expect(charges.map(\.scope) == [
                "profile", "profile-recovery", "personal-preference-recovery",
                "profile-presentations", "contact-alias-recovery", "group-nickname-recovery",
                "resource", "resource", "resource", "resource", "resource", "group-creations",
                "devices", "push", "push", "push",
            ])
            #expect(charges.map(\.cost) == [3, 3, 3, 6, 3, 3, 5, 5, 5, 5, 3, 3, 2, 1, 3, 3])
        }
    }

    @Test("authenticated limiter returns a no-store retry interval")
    func rejectsExhaustedBudget() async throws {
        try await withApp { app in
            let routes = app
                .grouped(AuthenticatedAccountMiddleware(
                    authenticator: AccountAuthenticationFake(fixture: .accepted)
                ))
                .grouped(AuthenticatedAccountRateLimitMiddleware(
                    limiter: AccountRateLimitRecorder(result: .rateLimited(retryAfterSeconds: 7))
                ))
            routes.get("api", "devices") { _ in "unreachable" }
            routes.post("api", "profile", "me", "operations", "recover") { _ in "unreachable" }

            try await app.testing { client in
                let response = try await client.send(.get, to: "api/devices", beforeSend: authenticatedHeaders)
                #expect(response.status == .tooManyRequests)
                #expect(response.headers[.retryAfter] == "7")
                #expect(response.headers[.cacheControl] == "no-store")
                let recovery = try await client.send(.post,to:"api/profile/me/operations/recover",beforeSend:authenticatedHeaders)
                #expect(recovery.status == .tooManyRequests)
                #expect(recovery.headers[.retryAfter] == "7")
                #expect(recovery.headers[.cacheControl] == "no-store")
            }
        }
    }
}

private func authenticatedHeaders(_ request: inout ClientRequest) throws {
    request.headers.bearerAuthorization = .init(token: "opaque")
    request.headers[HTTPField.Name("X-IM-Device-ID")!] = "00000000-0000-0000-0000-000000000902"
}

private enum AccountAuthenticationFixture: Sendable {
    case accepted
    case rejected
    case unavailable
}

private enum AccountAuthenticationFixtureError: Error { case unavailable }

private struct AccountAuthenticationFake: GatewayAuthenticator {
    let fixture: AccountAuthenticationFixture

    func authenticateSession(
        accessToken _: String,
        deviceID _: DeviceID
    ) throws -> GatewayAuthentication {
        switch fixture {
        case .accepted:
            return .init(
                userID: try .init("00000000-0000-0000-0000-000000000901"),
                expiresAt: nil
            )
        case .rejected:
            throw GatewayAuthenticationError.unauthenticated
        case .unavailable:
            throw AccountAuthenticationFixtureError.unavailable
        }
    }
}

private actor AccountRateLimitRecorder: AuthenticatedAccountRateLimiting {
    struct Charge: Sendable {
        let scope: String
        let cost: Int
    }

    private let result: AccountEdgeClientRateLimitResult
    private var recorded: [Charge] = []

    init(result: AccountEdgeClientRateLimitResult) {
        self.result = result
    }

    func consume(
        identity _: AuthenticatedConnection,
        scope: String,
        cost: Int
    ) -> AccountEdgeClientRateLimitResult {
        recorded.append(.init(scope: scope, cost: cost))
        return result
    }

    func charges() -> [Charge] { recorded }
}
