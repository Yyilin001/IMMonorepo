@testable import IMServerContracts
import Foundation
import HTTPTypes
import IMActorContracts
import IMCore
import IMServerHTTP
import Testing
import Vapor
import VaporTesting

@testable import IMServer
@testable import IMServerInfrastructure

struct VaporPersonalPreferenceRecoveryRoutesTests {
    @Test(arguments: ["pin-baseline", "moderation-baseline"])
    func cancelledBaselineRemainsCancellation(path: String) async throws {
        try await withApp { app in
            let actor = UserID(uuid: UUID()), room = RoomID(uuid: UUID()), message = MessageID(uuid: UUID())
            let observed = RouteCancellationObservation()
            let client = RoomRefAdministrationClient(caller: .init(timeout: .seconds(1)) { _, _, _ in
                throw RoomCallFailure.notAccepted(.cancelled)
            })
            app.middleware.use(RouteCancellationObserver(observed: observed))
            VaporGroupCapabilityRoutes(authenticator: PreferenceRouteAuthenticator(actor: actor), rooms: client).register(on: app)
            VaporMessageModerationRoutes(authenticator: PreferenceRouteAuthenticator(actor: actor), rooms: client).register(on: app)
            try await app.testing { http in
                let response = try await http.send(.get, to: URI(string: "api/rooms/\(room.rawValue)/messages/\(message.rawValue)/\(path)"), beforeSend: { request in
                    request.headers.bearerAuthorization = .init(token: "token")
                    request.headers[HTTPField.Name("X-IM-Device-ID")!] = UUID().uuidString
                })
                #expect(response.status == .internalServerError)
                #expect(await observed.didObserveCancellation())
            }
        }
    }

    @Test func routeBindsRoomActorAndReturnsNoStore() async throws {
        let app = try await Application(.testing)
        defer { Task { try? await app.shutdown() } }
        let actor = UserID(uuid: UUID())
        let room = RoomID(uuid: UUID())
        let command = try ConversationStateCommand(
            operationID: .init(uuid: UUID()), roomID: room, isPinned: true, isArchived: false, muteUntil: nil,
            expectedRevision: .initial, firstSubmissionDeadlineMilliseconds: 1000)
        let request = try PersonalPreferenceRecoveryRequest(
            identity: command.identity(actorUserID: actor), fingerprint: command.fingerprint(actorUserID: actor),
            action: .query)
        let client = RoomRefAdministrationClient(
            caller: .init(
                timeout: .seconds(1),
                invoke: { wire, user, _ in
                    guard user == actor, case .administration(.personalPreferenceRecovery(let value)) = wire,
                        value.request == request
                    else { throw RoomCallFailure.outcomeUnknown }
                    return .administration(.personalPreferenceRecovery(.unresolved))
                }))
        VaporPersonalPreferenceRecoveryRoutes(
            authenticator: PreferenceRouteAuthenticator(actor: actor), administration: client
        ).register(on: app)
        try await app.testing { http in
            let response = try await http.send(
                .post, to: URI(string: "api/rooms/\(room.rawValue)/personal-preferences/operations/recover"),
                beforeSend: { value in
                    value.headers.bearerAuthorization = .init(token: "token")
                    value.headers[HTTPField.Name("X-IM-Device-ID")!] = UUID().uuidString
                    try value.content.encode(request, using: JSONEncoder())
                })
            #expect(response.status == .ok)
            #expect(response.headers[.cacheControl] == "no-store")
            #expect(try await response.content.decode(PersonalPreferenceRecoveryResult.self) == .unresolved)
            let wrong = try await http.send(
                .post, to: URI(string: "api/rooms/\(UUID().uuidString)/personal-preferences/operations/recover"),
                beforeSend: { value in
                    value.headers.bearerAuthorization = .init(token: "token")
                    value.headers[HTTPField.Name("X-IM-Device-ID")!] = UUID().uuidString
                    try value.content.encode(request, using: JSONEncoder())
                })
            #expect(wrong.status == .badRequest)
            #expect(wrong.headers[.cacheControl] == "no-store")
        }
    }
}
private struct PreferenceRouteAuthenticator: GatewayAuthenticator {
    let actor: UserID
    func authenticateSession(accessToken: String, deviceID: DeviceID) async throws -> GatewayAuthentication {
        .init(userID: actor, expiresAt: nil)
    }
}

private actor RouteCancellationObservation {
    private var observed = false
    func record() { observed = true }
    func didObserveCancellation() -> Bool { observed }
}
private struct RouteCancellationObserver: Middleware, Sendable {
    let observed: RouteCancellationObservation
    func respond(to request: Request, chainingTo next: any Responder) async throws -> Response {
        do { return try await next.respond(to: request) }
        catch is CancellationError { await observed.record(); throw CancellationError() }
    }
}
