import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("HTTP adapters preserve observed transport failures")
struct HTTPFailurePropagationTests {
    @Test(arguments: [HTTPFailure.Certainty.notStarted, .outcomeUnknown, .responseReceived])
    func safetyAndSecretOperationsPreserveFailure(certainty: HTTPFailure.Certainty) async throws {
        let failure = HTTPFailure(kind: .httpStatus, service: "authentication", statusCode: 503,
            retryAfter: Date(timeIntervalSince1970: 2_000_000_000), certainty: certainty)
        let transport = FailingProofTransport(failure: failure)
        let revocation = try HTTPDeviceRevocationClient(endpoint: URL(string: "https://account.example/api/device-credentials/revoke")!, transport: transport)
        await #expect(throws: failure) {
            try await revocation.revoke(credential: .generate(), operationID: UUID())
        }
        let password = try PasswordLifecycleClient(baseURL: URL(string: "https://account.example/api/password")!, transport: transport)
        await #expect(throws: failure) {
            try await password.perform(.change, accountHandle: "alice", deviceID: DeviceID("device"),
                currentPassword: "old-password-123", newPassword: "new-password-123")
        }
        #expect(await transport.calls == 2)
    }
}

private actor FailingProofTransport: AuthHTTPTransport {
    let failure: HTTPFailure
    private(set) var calls = 0
    init(failure: HTTPFailure) { self.failure = failure }
    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        calls += 1
        throw failure
    }
}
