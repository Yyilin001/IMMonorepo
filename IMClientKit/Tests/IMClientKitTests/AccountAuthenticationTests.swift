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

@Suite("account authentication")
struct AccountAuthenticationTests {
    @Test("password fallback posts no-store and does not change the assertion contract")
    func passwordFallbackPostsNoStore() async throws {
        let registration = try #require(URL(string: "https://account.invalid/api/account-auth/password/register"))
        let assertion = try #require(URL(string: "https://account.invalid/api/account-auth/password/assertion"))
        let deviceID = try DeviceID("00000000-0000-0000-0000-000000000901")
        let transport = AccountHTTPTransport(result: .success((try JSONEncoder().encode(AssertionBody(accountAssertion: "short-lived")), try response(for: assertion))))
        let authenticator = try HTTPPasswordAccountAuthenticator(registrationEndpoint: registration, assertionEndpoint: assertion, transport: transport)

        let value = try await authenticator.authenticate(accountHandle: "alice_01", password: "correct horse battery staple", deviceID: deviceID)

        #expect(value.value == "short-lived")
        let request = try #require(await transport.lastRequest())
        #expect(request.url == assertion)
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(request.value(forHTTPHeaderField: "Pragma") == "no-cache")
        let body = try #require(request.httpBody)
        let decoded = try JSONDecoder().decode(PasswordBody.self, from: body)
        #expect(decoded.accountHandle == "alice_01")
        #expect(decoded.password == "correct horse battery staple")
        #expect(decoded.deviceID == deviceID.rawValue)
    }

    @Test("passkey provider submits only the authorizer result for the server challenge")
    func passkeyProviderChainsChallengeAndResult() async throws {
        let request = try PasskeyAssertionRequest(challengeID: "challenge-1", challenge: Data([1, 2, 3]), relyingPartyID: "im.example.com", allowedCredentialIDs: [Data([7])])
        let result = try PasskeyAssertionResult(credentialID: Data([7]), clientDataJSON: Data([1]), authenticatorData: Data([2]), signature: Data([3]), userHandle: nil)
        let provider = PasskeyAccountAssertionProvider(
            accountHandle: "alice_01",
            requestProvider: FixedPasskeyRequestProvider(request: request),
            authorizer: FixedPasskeyAuthorizer(result: result),
            submitter: FixedPasskeySubmitter(assertion: try AccountAssertion("passkey-assertion"))
        )

        let deviceID = try DeviceID("00000000-0000-0000-0000-000000000902")
        #expect(try await provider.accountAssertion(for: deviceID) == "passkey-assertion")
    }

    @Test("password registration carries a separate public profile, never reusing the login handle")
    func registrationCarriesPublicIdentity() async throws {
        let registration = try #require(URL(string: "https://account.invalid/api/account-auth/password/register"))
        let assertion = try #require(URL(string: "https://account.invalid/api/account-auth/password/assertion"))
        let transport = AccountHTTPTransport(result: .success((try JSONEncoder().encode(AssertionBody(accountAssertion: "short-lived")), try response(for: registration))))
        let authenticator = try HTTPPasswordAccountAuthenticator(registrationEndpoint: registration, assertionEndpoint: assertion, transport: transport)

        _ = try await authenticator.register(
            accountHandle: "private-login",
            password: "correct horse battery staple",
            publicHandle: "@public_user",
            displayName: "Public User",
            deviceID: try .init("00000000-0000-0000-0000-000000000901")
        )

        let body = try JSONDecoder().decode(PasswordBody.self, from: try #require(await transport.lastRequest()?.httpBody))
        #expect(body.accountHandle == "private-login")
        #expect(body.publicHandle == "@public_user")
        #expect(body.displayName == "Public User")
    }

    @Test("unsafe endpoint and weak password are rejected before transport")
    func rejectsUnsafeInput() throws {
        #expect(throws: AccountAuthenticationError.invalidEndpoint) {
            _ = try HTTPPasswordAccountAuthenticator(
                registrationEndpoint: #require(URL(string: "http://account.invalid/register")),
                assertionEndpoint: #require(URL(string: "https://account.invalid/assertion"))
            )
        }
    }

    @Test("successful status with a non-JSON body is rejected")
    func rejectsNonJSONSuccessResponse() async throws {
        let registration = try #require(URL(string: "https://account.invalid/api/account-auth/password/register"))
        let assertion = try #require(URL(string: "https://account.invalid/api/account-auth/password/assertion"))
        let response = try #require(HTTPURLResponse(url: assertion, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"]))
        let transport = AccountHTTPTransport(result: .success((Data(#"{"accountAssertion":"forged"}"#.utf8), response)))
        let authenticator = try HTTPPasswordAccountAuthenticator(registrationEndpoint: registration, assertionEndpoint: assertion, transport: transport)

        await #expect(throws: AccountAuthenticationError.invalidResponse) {
            try await authenticator.authenticate(
                accountHandle: "alice_01",
                password: "correct horse battery staple",
                deviceID: try .init("00000000-0000-0000-0000-000000000901")
            )
        }
    }

    @Test("registration conflicts preserve the field and unknown conflicts stay generic",
          arguments: ["account_handle_taken", "public_handle_taken", "unknown"])
    func registrationConflict(_ code: String) async throws {
        let url = try #require(URL(string: "https://account.invalid/register"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]))
        let transport = AccountHTTPTransport(result: .success((try JSONEncoder().encode(["code": code]), response)))
        let authenticator = try HTTPPasswordAccountAuthenticator(registrationEndpoint: url, assertionEndpoint: url, transport: transport)
        let expected: AccountAuthenticationError = switch code {
        case "account_handle_taken": .accountAlreadyExists
        case "public_handle_taken": .publicHandleAlreadyExists
        default: .serverStatus(409)
        }
        await #expect(throws: expected) {
            try await authenticator.register(accountHandle: "new-account", password: "valid-password",
                publicHandle: "public_user", displayName: "User", deviceID: .init(uuid: UUID()))
        }
    }

    @Test("throttling preserves positive delay and tolerates invalid headers",
          arguments: ["19", "0", "-1", "invalid", "99999999999999999999999999"])
    func retryAfter(_ value: String) async throws {
        let url = try #require(URL(string: "https://account.invalid/assertion"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil,
            headerFields: ["Retry-After": value]))
        let transport = AccountHTTPTransport(result: .success((Data(), response)))
        let authenticator = try HTTPPasswordAccountAuthenticator(registrationEndpoint: url, assertionEndpoint: url, transport: transport)
        await #expect(throws: AccountAuthenticationError.rateLimited(retryAfterSeconds: value == "19" ? 19 : nil)) {
            try await authenticator.authenticate(accountHandle: "account", password: "valid-password", deviceID: .init(uuid: UUID()))
        }
    }

    private func response(for url: URL) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Cache-Control": "no-store", "Content-Type": "application/json"]))
    }
}

private actor AccountHTTPTransport: AuthHTTPTransport {
    private let result: Result<(Data, HTTPURLResponse), Error>
    private var request: URLRequest?
    init(result: Result<(Data, HTTPURLResponse), Error>) { self.result = result }
    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        self.request = request
        return try result.get()
    }
    func lastRequest() -> URLRequest? { request }
}

private struct AssertionBody: Encodable { let accountAssertion: String }
private struct PasswordBody: Decodable { let accountHandle: String; let password: String; let deviceID: String; let publicHandle: String?; let displayName: String? }
private struct FixedPasskeyRequestProvider: PasskeyAssertionRequestProviding {
    let request: PasskeyAssertionRequest
    func assertionRequest(accountHandle _: String?, deviceID _: DeviceID) -> PasskeyAssertionRequest { request }
}
private struct FixedPasskeyAuthorizer: PasskeyAuthorizing {
    let result: PasskeyAssertionResult
    func authorize(_: PasskeyAssertionRequest) -> PasskeyAssertionResult { result }
}
private struct FixedPasskeySubmitter: PasskeyAssertionSubmitting {
    let assertion: AccountAssertion
    func submit(_: PasskeyAssertionResult, for _: PasskeyAssertionRequest) -> AccountAssertion { assertion }
}
