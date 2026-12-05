import IMServerApplication
import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import IMServerInfrastructure
import IMServerHTTP
import Testing
import Vapor
import VaporTesting

@Suite("Resource upload HTTP boundary")
struct ResourceRouteContractTests {
    @Test("every upload operation authenticates before decoding or resolving storage", arguments: ["", "/status", "/targets", "/finalize", "/cancel"])
    func authenticationPrecedesInput(path: String) async throws {
        try await withRoutes { app, boundary, _, device, _ in
            try await app.testing { client in
                for headers: HTTPFields in [[:], [.authorization: "Bearer test"], [HTTPField.Name("X-IM-Device-ID")!: device.rawValue]] {
                    let response = try await client.send(.post, headers: headers, to: URI(string: "api/resource-uploads" + path), beforeSend: {
                        $0.headers[.contentType] = "application/json"
                        $0.body = .init(string: "{malformed")
                    })
                    #expect(response.status == .unauthorized)
                }
            }
            #expect(await boundary.calls.isEmpty)
        }
    }

    @Test("required resource facts are checked before any storage access", arguments: ["", "/status", "/targets", "/finalize", "/cancel"])
    func invalidInputDoesNotResolve(path: String) async throws {
        try await withRoutes { app, boundary, _, device, _ in
            try await app.testing { client in
                let response = try await client.send(.post, headers: headers(device), to: URI(string: "api/resource-uploads" + path), beforeSend: {
                    $0.body = .init(string: "{}")
                })
                #expect(response.status == .badRequest)
            }
            #expect(await boundary.calls.isEmpty)
        }
    }

    @Test("authenticated actor and device reach every operation; caller-supplied identity cannot replace them", arguments: ["", "/status", "/targets", "/finalize", "/cancel"])
    func authenticatedIdentity(path: String) async throws {
        try await withRoutes { app, boundary, actor, device, room in
            let locator = ResourceUploadLocator(home: .room(room), sessionID: .init(uuid: UUID()))
            let encoder = JSONEncoder()
            let encoded: Data
            switch path {
            case "": encoded = try encoder.encode(ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
                usage: .messageAttachment(room), contentType: "text/plain", byteCount: 3, checksum: .init(value: String(repeating: "a", count: 64))))
            case "/status": encoded = try encoder.encode(locator)
            case "/targets": encoded = try encoder.encode(ResourceUploadTargetsRequest(locator: locator, generation: 1))
            case "/finalize": encoded = try encoder.encode(ResourceUploadFinalizeRequest(locator: locator, generation: 1))
            default: encoded = try encoder.encode(ResourceUploadCancelRequest(locator: locator, generation: 1))
            }
            var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            json["actorUserID"] = UUID().uuidString
            json["deviceID"] = UUID().uuidString
            let data = try JSONSerialization.data(withJSONObject: json)
            try await app.testing { client in
                let response = try await client.send(.post, headers: headers(device), to: URI(string: "api/resource-uploads" + path), beforeSend: {
                    $0.body = .init(data: data)
                })
                // The recording resolver rejects access. The HTTP boundary must not
                // reveal whether this is a missing object or a different owner.
                #expect(response.status == .notFound)
            }
            let calls = await boundary.calls
            try #require(calls.count == 1)
            #expect(calls[0].home == .room(room) && calls[0].actor == actor && calls[0].device == device)
            #expect(calls[0].usage == (path.isEmpty ? .messageAttachment(room) : nil))
        }
    }

    private func headers(_ device: DeviceID) -> HTTPFields {
        [.authorization: "Bearer test", .contentType: "application/json", HTTPField.Name("X-IM-Device-ID")!: device.rawValue]
    }

    private func withRoutes(_ body: (Application, ResourceRouteBoundary, UserID, DeviceID, RoomID) async throws -> Void) async throws {
        try await withApp { app in
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let actor = UserID(uuid: UUID()), device = DeviceID(uuid: UUID()), room = RoomID(uuid: UUID())
            let boundary = ResourceRouteBoundary()
            let binding = try StorageBinding(id: "contract", configurationRevision: 1)
            let storage = try LocalResourceStorage(root: root.appendingPathComponent("objects"), binding: binding)
            let registry = try ResourceStorageRegistry(storages: [storage], defaultBinding: binding)
            let provider = try LocalFilesystemMediaProvider(rootDirectory: root.appendingPathComponent("uploads"),
                targetBaseURL: #require(URL(string: "https://resource.invalid")), signingKey: Data(repeating: 1, count: 32))
            let service = try ResourceService(resolve: { home, usage, actor, device in
                try await boundary.resolve(home: home, usage: usage, actor: actor, device: device)
            }, registry: registry, transports: [LocalResourceUploadTransport(binding: binding, provider: provider)], maximumBytes: 100,
                allocate: { _ in Issue.record("rejected requests cannot allocate storage"); return try storage.allocate() })
            VaporResourceRoutes(authenticator: ResourceRouteAuthentication(actor: actor), service: service).register(on: app)
            try await body(app, boundary, actor, device, room)
        }
    }
}

private struct ResourceRouteAuthentication: GatewayAuthenticator {
    let actor: UserID
    func authenticateSession(accessToken: String, deviceID: DeviceID) async throws -> GatewayAuthentication {
        #expect(accessToken == "test")
        return .init(userID: actor, expiresAt: nil)
    }
}

private actor ResourceRouteBoundary {
    struct Call: Sendable { let home: ResourceHome; let usage: ResourceUsage?; let actor: UserID; let device: DeviceID }
    private(set) var calls: [Call] = []
    func resolve(home: ResourceHome, usage: ResourceUsage?, actor: UserID, device: DeviceID) throws -> PostgresResourceLifecycleStore {
        calls.append(.init(home: home, usage: usage, actor: actor, device: device))
        throw MediaStoreError.uploadNotAuthorized
    }
}
