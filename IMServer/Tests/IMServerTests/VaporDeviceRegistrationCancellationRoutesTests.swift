import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import IMServerInfrastructure
import IMServerHTTP
import Testing
import Vapor
import VaporTesting

@Suite("Registration cancellation HTTP route")
struct VaporDeviceRegistrationCancellationRoutesTests {
    private func cancellation() throws -> DeviceRegistrationCancellation {
        try .init(deviceID: DeviceID(UUID().uuidString), operationID: UUID(), proof: .generate(), issueBeforeMilliseconds: 1_800_000_000_000)
    }

    @Test("cancelled, expired and infrastructure failure have distinct opaque responses", arguments: [204, 208, 410, 400, 503])
    func outcomes(status: Int) async throws {
        try await withApp { app in
            let service = CancellationRouteRecorder(status: status)
            VaporDeviceRegistrationCancellationRoutes(service: service).register(on: app)
            let value = try cancellation()
            try await app.testing { client in
                let response = try await client.send(.post, to: URI(string: VaporDeviceRegistrationCancellationRoutes.path), beforeSend: { request in
                request.headers.bearerAuthorization = .init(token: "unrelated-new-account-token")
                try request.content.encode(DeviceRegistrationCancellationHTTPRequest(value))
            })
                #expect(response.status.code == (status == 208 ? 204 : status))
                #expect(response.headers[.cacheControl] == "no-store")
                #expect(response.headers[.pragma] == "no-cache")
                #expect((try await response.body.data() ?? Data()).isEmpty)
            }
            #expect(await service.request() == value)
        }
    }

    @Test("rejects account targeting, incomplete or malformed proof identities and oversized input", arguments: ["userID", "null-user", "unknown", "missing-proof", "access-proof", "bad-device", "bad-operation", "bad-deadline", "null-deadline", "malformed", "oversized", "oversized-form", "form"])
    func validation(scenario: String) async throws {
        try await withApp { app in
            let service = CancellationRouteRecorder(status: 204)
            VaporDeviceRegistrationCancellationRoutes(service: service).register(on: app)
            var body = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(cancellation())) as? [String: Any])
            switch scenario {
            case "userID": body["userID"] = UUID().uuidString
            case "null-user": body["userID"] = NSNull()
            case "unknown": body["accessToken"] = "unrelated-token"
            case "missing-proof": body.removeValue(forKey: "proof")
            case "access-proof": body["proof"] = DeviceRevocationCredential.generate().rawValue
            case "bad-device": body["deviceID"] = "not-a-uuid"
            case "bad-operation": body["operationID"] = "not-a-uuid"
            case "bad-deadline": body["issueBeforeMilliseconds"] = Int64.max
            case "null-deadline": body["issueBeforeMilliseconds"] = NSNull()
            case "oversized", "oversized-form": body["proof"] = String(repeating: "x", count: 2_048)
            default: break
            }
            let data = scenario == "malformed" ? Data("{".utf8) : try JSONSerialization.data(withJSONObject: body)
            try await app.testing { client in
                let response = try await client.send(.post, to: URI(string: VaporDeviceRegistrationCancellationRoutes.path), beforeSend: { request in
                request.headers[.contentType] = scenario == "form" || scenario == "oversized-form" ? "application/x-www-form-urlencoded" : "application/json"
                request.body = .init(data: data)
            })
                #expect(response.status == (scenario == "oversized" || scenario == "oversized-form" ? .contentTooLarge : .badRequest))
            }
            #expect(await service.request() == nil)
        }
    }

    @Test("trusted edge and client address budget are required", arguments: ["missing-proof", "missing-address", "limited", "limiter-failed", "allowed"])
    func middleware(scenario: String) async throws {
        try await withApp { app in
            let edge = Data(repeating: 0x43, count: 32).base64EncodedString()
            app.middleware.use(AccountEdgeAuthenticationMiddleware(secret: try .init(base64Encoded: edge)))
            app.middleware.use(AccountEdgeClientRateLimitMiddleware(limiter: CancellationRouteLimiter(scenario: scenario),
                limitedPaths: [VaporDeviceRegistrationCancellationRoutes.path]))
            let service = CancellationRouteRecorder(status: 204)
            VaporDeviceRegistrationCancellationRoutes(service: service).register(on: app)
            let value = try cancellation()
            try await app.testing { client in
                let response = try await client.send(.post, to: URI(string: VaporDeviceRegistrationCancellationRoutes.path), beforeSend: { request in
                if scenario != "missing-proof" { request.headers[AccountEdgeAuthenticationMiddleware.headerName] = edge }
                if scenario != "missing-address" { request.headers[AccountEdgeAuthenticationMiddleware.clientAddressHeaderName] = "192.0.2.16" }
                try request.content.encode(DeviceRegistrationCancellationHTTPRequest(value))
            })
                let status: HTTPResponse.Status
                switch scenario {
                case "missing-proof", "missing-address": status = .forbidden
                case "limited": status = .tooManyRequests
                case "limiter-failed": status = .serviceUnavailable
                default: status = .noContent
                }
                #expect(response.status == status)
                if scenario == "limited" { #expect(response.headers[.retryAfter] == "19") }
            }
            #expect((await service.request() != nil) == (scenario == "allowed"))
        }
    }
}

private actor CancellationRouteRecorder: DeviceRegistrationCancelling {
    let status: Int
    private var recorded: DeviceRegistrationCancellation?
    init(status: Int) { self.status = status }
    func cancel(_ request: DeviceRegistrationCancellation) throws -> DeviceRegistrationCancellationOutcome {
        recorded = request
        switch status {
        case 204: return .applied
        case 208: return .idempotent
        case 410: return .expired
        case 400: throw DeviceSessionServiceError.invalidRequest
        default: throw DeviceSessionServiceError.unavailable
        }
    }
    func request() -> DeviceRegistrationCancellation? { recorded }
}

private struct CancellationRouteLimiter: AccountEdgeClientRateLimiting {
    let scenario: String
    func consume(address: AccountEdgeClientAddress) throws -> AccountEdgeClientRateLimitResult {
        if scenario == "limiter-failed" { throw DeviceSessionServiceError.unavailable }
        return scenario == "limited" ? .rateLimited(retryAfterSeconds: 19) : .allowed
    }
}
