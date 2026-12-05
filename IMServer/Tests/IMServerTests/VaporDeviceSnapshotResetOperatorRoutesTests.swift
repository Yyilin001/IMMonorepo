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

@Suite("Vapor device snapshot-reset operator routes")
struct VaporDeviceSnapshotResetOperatorRoutesTests {
    @Test("operator reset is bearer-gated, no-store, and forwards one durable command")
    func stagesReset() async throws {
        try await withApp { app in
            let token = Data(repeating: 0x41, count: 32).base64EncodedString()
            let userID = try UserID("00000000-0000-0000-0000-000000000851")
            let deviceID = try DeviceID("00000000-0000-0000-0000-000000000852")
            let operationID = UUID(uuidString: "00000000-0000-0000-0000-000000000853")!
            let service = SnapshotResetRouteService()
            VaporDeviceSnapshotResetOperatorRoutes(
                authenticator: try .init(base64EncodedBearerToken: token),
                service: service
            ).register(on: app)

            try await app.testing { client in
                let response = try await client.send(.post, to: "internal/api/device-snapshots/reset", beforeSend: { request in
                request.headers.bearerAuthorization = .init(token: token)
                try request.content.encode(DeviceSnapshotResetHTTPRequest(operationID: operationID, userID: userID.rawValue, deviceID: deviceID.rawValue))
            })
                #expect(response.status == .ok)
                #expect(response.headers[.cacheControl] == "no-store")
                var decoded: DeviceSnapshotResetHTTPResponse?
                decoded = try await response.content.decode(DeviceSnapshotResetHTTPResponse.self)
                #expect(decoded == .init(operationID: operationID, generation: 3, state: .preparing, wasIdempotent: false))
            }
            let command = try #require(await service.command())
            #expect(command.userID == userID)
            #expect(command.deviceID == deviceID)
            #expect(command.operationID == operationID)
        }
    }

    @Test("reset rejects malformed and unauthorized requests before staging")
    func rejectsInvalidRequests() async throws {
        try await withApp { app in
            let token = Data(repeating: 0x42, count: 32).base64EncodedString()
            let service = SnapshotResetRouteService()
            VaporDeviceSnapshotResetOperatorRoutes(authenticator: try .init(base64EncodedBearerToken: token), service: service).register(on: app)
            try await app.testing { client in
                let response = try await client.send(.post, to: "internal/api/device-snapshots/reset")
                #expect(response.status == .unauthorized)
            }
            #expect(await service.command() == nil)
        }
    }
}

private actor SnapshotResetRouteService: DeviceSnapshotResetting {
    private var received: DeviceSnapshotResetCommand?
    func stage(_ command: DeviceSnapshotResetCommand) -> DeviceSnapshotResetResult {
        received = command
        return .init(generation: 3, state: .preparing, wasIdempotent: false)
    }
    func command() -> DeviceSnapshotResetCommand? { received }
}
