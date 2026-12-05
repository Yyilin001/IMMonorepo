import IMServerApplication
import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import IMServerInfrastructure
@testable import IMServerHTTP
import Testing
import Vapor
import VaporTesting

@Suite("profile update routes")
struct VaporProfileUpdateRoutesTests {
    @Test("profile writes require credentials, retain the revision fence, and return no-store")
    func updatesProfile() async throws {
        try await withApp { app in
            let actor = try UserID("00000000-0000-0000-0000-000000000811")
            let view = try updateFixtureProfile(userID: actor, revision: 2)
            let profiles = ProfileUpdateRouteStore(snapshot: view)
            VaporProfileUpdateRoutes(
                authenticator: ProfileUpdateRouteAuthenticator(userID: actor),
                profiles: .init(store: profiles, reader: profiles)
            ).register(on: app)

            try await app.testing { client in
                let response = try await client.send(.put, to: "api/profile/me", beforeSend: { request in
                request.headers.bearerAuthorization = .init(token: "access-token")
                request.headers[HTTPField.Name("X-IM-Device-ID")!] = "00000000-0000-0000-0000-000000000812"
                try request.content.encode(ProfileUpdateHTTPRequest(
                    operationID: "00000000-0000-0000-0000-000000000813",
                    expectedRevision: 1,
                    patch: .init(displayName: .set("更新后名称")),
                    firstSubmissionDeadlineMilliseconds: 4_000_000_000_000
                ))
            })
                #expect(response.status == .ok)
                #expect(response.headers[.cacheControl] == "no-store")
                let body = try await response.content.decode(ProfileUpdateResult.self)
                #expect(body.currentSnapshot?.publicIdentity?.displayName == "资料名称")
                #expect(body.receipt.outcome == .committed(revision: try #require(ProfileRevision(rawValue: 2)), visibilityRevision: try #require(ProfileRevision(rawValue: 2))))
            }
        }
    }

    @Test("revision conflict returns an authoritative rejection receipt")
    func reportsConflict() async throws {
        try await withApp { app in
            let actor = try UserID("00000000-0000-0000-0000-000000000821")
            let currentRevision = try #require(ProfileRevision(rawValue: 9))
            let profiles = ProfileUpdateRouteStore(snapshot: try updateFixtureProfile(userID: actor, revision: 9), rejection: .revisionConflict(current: currentRevision))
            VaporProfileUpdateRoutes(
                authenticator: ProfileUpdateRouteAuthenticator(userID: actor),
                profiles: .init(store: profiles, reader: profiles)
            ).register(on: app)

            try await app.testing { client in
                let response = try await client.send(.put, to: "api/profile/me", beforeSend: { request in
                request.headers.bearerAuthorization = .init(token: "access-token")
                request.headers[HTTPField.Name("X-IM-Device-ID")!] = "00000000-0000-0000-0000-000000000822"
                try request.content.encode(ProfileUpdateHTTPRequest(
                    operationID: "00000000-0000-0000-0000-000000000823",
                    expectedRevision: 1,
                    patch: .init(displayName: .set("冲突名称")),
                    firstSubmissionDeadlineMilliseconds: 4_000_000_000_000
                ))
            })
                #expect(response.status == .ok)
                let body = try await response.content.decode(ProfileUpdateResult.self)
                #expect(body.receipt.outcome == .rejected(.revisionConflict(current: currentRevision)))
            }
        }
    }
    @Test("own-profile reads and unresolved recovery use the Core wire contract with no-store")
    func readsAndRecovery() async throws {
        let app=try await Application(.testing)
        defer { Task { try? await app.shutdown() } }
        let actor=UserID(uuid:UUID()), snapshot=try updateFixtureProfile(userID:actor,revision:3)
        let store=ProfileUpdateRouteStore(snapshot:snapshot)
        VaporProfileUpdateRoutes(authenticator:ProfileUpdateRouteAuthenticator(userID:actor),profiles:.init(store:store,reader:store)).register(on:app)
        try await app.testing { client in
            let read=try await client.send(.get,to:"api/profile/me",beforeSend:{ request in
                request.headers.bearerAuthorization = .init(token:"access-token")
                request.headers[HTTPField.Name("X-IM-Device-ID")!] = UUID().uuidString
            })
            #expect(try await read.content.decode(ProfileView.self) == snapshot)
            #expect(read.headers[.cacheControl] == "no-store")
            let fingerprint=try OperationFingerprint(kind:.profileUpdate,fields:[.init("field",.text("name"))])
            let recovery=try await client.send(.post,to:"api/profile/me/operations/recover",beforeSend:{ request in
                request.headers.bearerAuthorization = .init(token:"access-token")
                request.headers[HTTPField.Name("X-IM-Device-ID")!] = UUID().uuidString
                try request.content.encode(ProfileOperationRecoveryHTTPRequest(operationID:UUID().uuidString,fingerprint:fingerprint,action:.query))
            })
            #expect(recovery.status == .ok)
            #expect(recovery.headers[.cacheControl] == "no-store")
            #expect(try await recovery.content.decode(ProfileOperationRecoveryResult.self) == .unresolved)
        }
    }

}

private struct ProfileUpdateRouteAuthenticator: GatewayAuthenticator {
    let userID: UserID
    func authenticateSession(accessToken: String, deviceID _: DeviceID) async throws -> GatewayAuthentication {
        guard accessToken == "access-token" else { throw ProfileUpdateRouteTestError.denied }
        return .init(userID: userID, expiresAt: nil)
    }
}

private actor ProfileUpdateRouteStore: ProfileUpdateStore, OwnProfileReading {
    let snapshot: ProfileView
    let rejection: ProfileOperationRejection?
    init(snapshot: ProfileView, rejection: ProfileOperationRejection? = nil) { self.snapshot=snapshot; self.rejection=rejection }
    func update(_ command: ProfileUpdateCommand) async throws -> ProfileUpdateResult {
        let outcome: ProfileOperationTerminalOutcome = rejection.map { .rejected($0) } ?? .committed(revision:snapshot.revision,visibilityRevision:snapshot.visibilityRevision)
        return try .init(receipt:.init(actorUserID:command.actorUserID,operationID:command.operationID,fingerprint:command.fingerprint,outcome:outcome,resolvedAtMilliseconds:1000),currentSnapshot:snapshot)
    }
    func recover(_ request:ProfileOperationRecoveryRequest) async throws -> ProfileOperationRecoveryResult { .unresolved }
    func currentProfile(for _:UserID) async throws -> ProfileView { snapshot }
}

private func updateFixtureProfile(userID: UserID, revision: UInt64) throws -> ProfileView {
    try .init(
        userID: userID,
        publicIdentity: .init(userID: userID, handle: .init("profile_user"), displayName: "资料名称", accountKind: .regular),
        avatar: nil,
        state: .active,
        revision: try #require(ProfileRevision(rawValue: revision)),
        visibilityRevision: try #require(ProfileRevision(rawValue: revision))
    )
}

private enum ProfileUpdateRouteTestError: Error { case denied }
