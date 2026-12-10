import Foundation
import HTTPTypes
import IMCore
@testable import IMServerContracts
@testable import IMServerHTTP
import Testing
import Vapor
import VaporTesting

@Suite("Vapor Push notification resolve routes")
struct VaporPushNotificationResolveRoutesTests {
    private let userID = UserID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000701")!)
    private let deviceID = DeviceID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000702")!)
    private let roomID = RoomID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000703")!)
    private let messageID = MessageID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000704")!)
    private let validSecret = String(repeating: "f", count: 64)

    @Test("authorized pull secret resolves room notification content with no-store headers")
    func resolvesNotificationContent() async throws {
        try await withApp { app in
            let authenticator = StubPullAuthenticator(expectedDeviceID: deviceID, expectedSecret: validSecret, userID: userID)
            let expected = ResolvedPushNotificationContent(
                roomKind: .group,
                title: "研发群",
                subtitle: "Alice",
                body: "今晚发版",
                isWithdrawn: false,
                isRoomMuted: false,
                badgeCount: 6
            )
            let resolver = StubPushContentResolver(result: .success(expected))
            VaporPushNotificationResolveRoutes(
                authenticator: authenticator,
                resolver: resolver
            ).register(on: app)

            let requestBody = PushNotificationResolveHTTPRequest(
                roomID: roomID.rawValue,
                messageID: messageID.rawValue
            )
            try await app.testing { client in
                let response = try await client.send(
                    .post,
                    headers: [
                        .authorization: "Bearer \(validSecret)",
                        HTTPField.Name("X-IM-Device-ID")!: deviceID.rawValue,
                    ],
                    to: "api/push-notifications/resolve",
                    beforeSend: { request in
                        try request.content.encode(requestBody)
                    }
                )
                #expect(response.status == .ok)
                #expect(response.headers[.cacheControl] == "no-store")
                #expect(response.headers[.pragma] == "no-cache")
                let bodyText = try #require(try await response.body.string())
                let decoded = try JSONDecoder().decode(
                    ResolvedPushNotificationContent.self,
                    from: Data(bodyText.utf8)
                )
                #expect(decoded == expected)
            }
        }
    }

    @Test("missing or invalid pull secret returns 401 and membership rejection returns 403")
    func mapsAuthenticationAndAuthorizationErrors() async throws {
        try await withApp { app in
            let authenticator = StubPullAuthenticator(expectedDeviceID: deviceID, expectedSecret: validSecret, userID: userID)
            let resolver = StubPushContentResolver(result: .failure(PushNotificationResolveError.forbidden))
            VaporPushNotificationResolveRoutes(
                authenticator: authenticator,
                resolver: resolver
            ).register(on: app)

            let requestBody = PushNotificationResolveHTTPRequest(
                roomID: roomID.rawValue,
                messageID: messageID.rawValue
            )
            try await app.testing { client in
                let unauthorized = try await client.send(
                    .post,
                    headers: [
                        .authorization: "Bearer \(String(repeating: "0", count: 64))",
                        HTTPField.Name("X-IM-Device-ID")!: deviceID.rawValue,
                    ],
                    to: "api/push-notifications/resolve",
                    beforeSend: { request in
                        try request.content.encode(requestBody)
                    }
                )
                #expect(unauthorized.status == .unauthorized)
                #expect(unauthorized.headers[.cacheControl] == "no-store")

                let forbidden = try await client.send(
                    .post,
                    headers: [
                        .authorization: "Bearer \(validSecret)",
                        HTTPField.Name("X-IM-Device-ID")!: deviceID.rawValue,
                    ],
                    to: "api/push-notifications/resolve",
                    beforeSend: { request in
                        try request.content.encode(requestBody)
                    }
                )
                #expect(forbidden.status == .forbidden)
                #expect(forbidden.headers[.cacheControl] == "no-store")
            }
        }
    }
}

private struct StubPullAuthenticator: PushNotificationPullAuthenticating {
    let expectedDeviceID: DeviceID
    let expectedSecret: String
    let userID: UserID

    func authenticateNotificationPull(deviceID: DeviceID, pullSecret: String, now _: Date) throws -> UserID {
        guard deviceID == expectedDeviceID, pullSecret == expectedSecret else {
            throw PushNotificationResolveError.unauthenticated
        }
        return userID
    }
}

private struct StubPushContentResolver: PushNotificationContentResolving {
    let result: Result<ResolvedPushNotificationContent, any Error>

    func resolve(
        actorUserID _: UserID,
        request _: PushNotificationResolveRequest,
        now _: Date
    ) throws -> ResolvedPushNotificationContent {
        try result.get()
    }
}
