import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import IMV2ClientRuntime
import IMV2Core
import Testing

struct V2AccountOperationHTTPTests {
    private let base = URL(string: "https://account.example/prefix")!

    @Test(arguments: [200, 429, 503])
    func retryHintIsBoundToTheSubmittedCommand(status: Int) async throws {
        let command = try V2DirectRoomOperationCommand(actorUserID: .init(uuid: UUID()), operationID: .init(uuid: UUID()),
            targetUserID: .init(uuid: UUID()), firstSubmissionDeadlineMilliseconds: 100)
        let other = try V2DirectRoomOperationCommand(actorUserID: command.actorUserID, operationID: .init(uuid: UUID()),
            targetUserID: command.targetUserID, firstSubmissionDeadlineMilliseconds: 100)
        for source in [command, other] {
            let hint = try V2MessageOperationRetryHint(identity: source.identity, fingerprint: source.fingerprint,
                                                      reason: .rateLimited, retryAfterMilliseconds: 50)
            let body = try JSONEncoder().encode(V2DirectRoomOperationResult.deferred(hint))
            let io = OperationHTTPFixture { request in
                #expect(request.url?.path == "/prefix/v2/direct-room-operations/submit")
                #expect(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "Authorization") == "Bearer token")
                return (body, HTTPURLResponse(url: base, statusCode: status, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json", "Retry-After": "3"])!)
            }
            let client = try V2HTTPDirectRoomOperationClient(baseURL: base, credentials: io, transport: io)
            if command == source {
                guard case .deferred(let result) = try await client.submit(command) else {
                    Issue.record("Expected a bound retry hint"); return
                }
                #expect(result.retryAfterMilliseconds == (status == 200 ? 50 : 3_000))
            } else {
                await #expect(throws: V2OperationWorkError.identityConflict) { try await client.submit(command) }
            }
        }
    }

    @Test(arguments: ["nonJSON", "missingHint", "oversize", "unboundedDelay"])
    func unavailableWithoutUsableHintRemainsAnHTTPFailure(scenario: String) async throws {
        let command = try V2DirectRoomOperationCommand(actorUserID: .init(uuid: UUID()), operationID: .init(uuid: UUID()),
            targetUserID: .init(uuid: UUID()), firstSubmissionDeadlineMilliseconds: 100)
        let hint = try V2MessageOperationRetryHint(identity: command.identity, fingerprint: command.fingerprint,
                                                  reason: .admissionUnavailable, retryAfterMilliseconds: nil)
        let encoded = try JSONEncoder().encode(scenario == "missingHint" ? .unresolved : V2DirectRoomOperationResult.deferred(hint))
        let io = OperationHTTPFixture { request in
            let body = scenario == "oversize" ? encoded + Data(repeating: 32, count: 65_537) : encoded
            return (body, HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil,
                headerFields: ["Content-Type": scenario == "nonJSON" ? "text/plain" : "application/json",
                               "Retry-After": scenario == "unboundedDelay" ? "86401" : "1"])!)
        }
        let client = try V2HTTPDirectRoomOperationClient(baseURL: base, credentials: io, transport: io)
        do {
            _ = try await client.submit(command)
            Issue.record("Expected an HTTP failure")
        } catch let failure as V2HTTPFailure {
            #expect(failure.kind == .httpStatus && failure.statusCode == 503 && failure.certainty == .responseReceived)
        }
    }

    @Test func invalidOrCancelledRequestsDoNotReachTransport() async throws {
        let io = OperationHTTPFixture(cancelDuringCredentialLookup: true) { _ in
            Issue.record("Rejected request reached the transport"); throw URLError(.badURL)
        }
        let http = try V2AccountOperationHTTP(baseURL: base, credentials: io, transport: io)
        await #expect(throws: V2OperationWorkError.invalidRecord) { try await http.post("v2/test", body: Data([0, 1]), limit: 1) }
        #expect(await io.credentialReads == 0)
        let task = Task { try await http.get("v2/test") }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await io.credentialReads == 1)
    }

    @Test(arguments: [65_536, 65_537])
    func responseLimitAcceptsExactly64KiB(bytes: Int) throws {
        let http = HTTPURLResponse(url: base, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        let response = V2AccountOperationHTTP.Response(data: Data([49] + Array(repeating: 32, count: bytes - 1)), http: http)
        if bytes == 65_536 { #expect(try response.decode(Int.self) == 1) }
        else { #expect(throws: V2HTTPFailure(kind: .invalidResponse, service: "accountAPI", statusCode: 200)) { try response.decode(Int.self) } }
    }
}

private actor OperationHTTPFixture: V2ClientMediaEdgeCredentialProvider, V2ClientMediaEdgeHTTPTransport {
    private(set) var credentialReads = 0
    let cancelDuringCredentialLookup: Bool
    let respond: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    init(cancelDuringCredentialLookup: Bool = false, respond: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        self.cancelDuringCredentialLookup = cancelDuringCredentialLookup
        self.respond = respond
    }
    func mediaEdgeCredentials() -> V2ClientMediaEdgeCredentials {
        credentialReads += 1
        if cancelDuringCredentialLookup { withUnsafeCurrentTask { $0?.cancel() } }
        return .init(accessToken: "token", deviceID: .init(uuid: UUID()))
    }
    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) { try respond(request) }
}
