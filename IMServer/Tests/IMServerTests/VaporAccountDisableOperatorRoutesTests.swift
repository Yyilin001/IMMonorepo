import IMServerApplication
import IMServerContracts
import HTTPTypes
import Foundation
import IMCore
import IMServerHTTP
import Testing
import Vapor
import VaporTesting

@Suite("Vapor account-disable operator routes")
struct VaporAccountDisableOperatorRoutesTests {
    @Test("account-disable responses reject unrepresentable timestamps and preserve floor rounding", arguments: ["disabled", "idempotent", "already_disabled"])
    func responseClockBounds(kind: String) async throws {
        try await withApp { app in
            let token = Data(repeating: 14, count: 32).base64EncodedString()
            let service = AccountDisableRouteService()
            VaporAccountDisableOperatorRoutes(authenticator: try .init(base64EncodedBearerToken: token), service: service).register(on: app)
            let input = AccountDisableHTTPRequest(operationID: UUID(), userID: UUID().uuidString, reason: .userRequested)
            func outcome(_ date: Date) -> AccountDisableOutcome {
                switch kind {
                case "idempotent": .idempotent(disabledAt: date)
                case "already_disabled": .alreadyDisabled(disabledAt: date)
                default: .disabled(disabledAt: date)
                }
            }
            let badDates = [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, Double(Int64.max) / 1_000, Double(Int64.min) / 1_000 - 2].map { Date(timeIntervalSince1970: $0) }
            for bad in badDates {
                await service.setOutcome(outcome(bad))
                try await app.testing { client in
                    let response = try await client.send(.post, headers: [.authorization: "Bearer \(token)"], to: "internal/api/accounts/disable", beforeSend: { request in
                    try request.content.encode(input)
                })
                    #expect(response.status == .serviceUnavailable)
                    #expect(response.headers[.cacheControl] == "no-store")
                    #expect(response.headers[.pragma] == "no-cache")
                    #expect((try await response.body.data() ?? Data()).isEmpty)
                }
            }
            await service.setFailure(.unavailable)
            try await app.testing { client in
                let response = try await client.send(.post, headers: [.authorization: "Bearer \(token)"], to: "internal/api/accounts/disable", beforeSend: { request in
                try request.content.encode(input)
            })
                #expect(response.status == .serviceUnavailable)
                #expect(response.headers[.cacheControl] == "no-store")
                #expect(response.headers[.pragma] == "no-cache")
                #expect((try await response.body.data() ?? Data()).isEmpty)
            }
            for (error, status) in [(AccountDisableError.operationConflict, HTTPResponse.Status.conflict), (.invalidUserID, .badRequest)] {
                await service.setFailure(error)
                try await app.testing { client in
                    let response = try await client.send(.post, headers: [.authorization: "Bearer \(token)"], to: "internal/api/accounts/disable", beforeSend: { request in
                    try request.content.encode(input)
                })
                    #expect(response.status == status)
                }
            }
            let validDates: [(Double, Int64)] = [
                (0, 0), (1.25, 1_250), (-1.00025, -1_001),
                (1_750_000_000.125, 1_750_000_000_125),
                (946_684_800 - 211_813_488_000, -210_866_803_200_000),
                (946_684_800 + 9_223_371_331_200 - 10, 9_224_318_015_990_000)
            ]
            for (seconds, expected) in validDates {
                await service.setOutcome(outcome(Date(timeIntervalSince1970: seconds)))
                try await app.testing { client in
                    let response = try await client.send(.post, headers: [.authorization: "Bearer \(token)"], to: "internal/api/accounts/disable", beforeSend: { request in
                    try request.content.encode(input)
                })
                    #expect(response.status == .ok)
                    #expect(response.headers[.cacheControl] == "no-store")
                    #expect(response.headers[.pragma] == "no-cache")
                    var decoded: AccountDisableHTTPResponse?
                    decoded = try await response.content.decode(AccountDisableHTTPResponse.self)
                    #expect(decoded?.operationID == input.operationID)
                    #expect(decoded?.outcome == kind)
                    #expect(decoded?.disabledAtMilliseconds == expected)
                }
            }
            #expect(await service.receivedCommand()?.operationID == input.operationID)
        }
    }

    @Test("account disable requires its dedicated credential and returns an audited no-store result")
    func authorizedDisable() async throws {
        try await withApp { app in
            let token = Data(repeating: 14, count: 32).base64EncodedString()
            let service = AccountDisableRouteService()
            VaporAccountDisableOperatorRoutes(
                authenticator: try .init(base64EncodedBearerToken: token), service: service
            ).register(on: app)
            let input = AccountDisableHTTPRequest(
                operationID: UUID(uuidString: "00000000-0000-0000-0000-000000000981")!,
                userID: "00000000-0000-0000-0000-000000000982", reason: .credentialCompromise
            )

            try await app.testing { client in
                let response = try await client.send(.post, headers: [.authorization: "Bearer \(token)"], to: "internal/api/accounts/disable", beforeSend: { request in
                try request.content.encode(input)
            })
                #expect(response.status == .ok)
                #expect(response.headers[.cacheControl] == "no-store")
                #expect(response.headers[.pragma] == "no-cache")
                var decoded: AccountDisableHTTPResponse?
                decoded = try await response.content.decode(AccountDisableHTTPResponse.self)
                #expect(decoded?.operationID == input.operationID)
                #expect(decoded?.outcome == "disabled")
                #expect(decoded?.disabledAtMilliseconds == 1_750_000_000_000)
            }
            let command = try #require(await service.receivedCommand())
            #expect(command.userID.rawValue == input.userID)
            #expect(command.operationID == input.operationID)
            #expect(command.reason == .credentialCompromise)
        }
    }

    @Test("account disable refuses unauthenticated and malformed requests before calling the service")
    func rejectsUnauthenticatedOrMalformedRequest() async throws {
        try await withApp { app in
            let token = Data(repeating: 15, count: 32).base64EncodedString()
            let service = AccountDisableRouteService()
            VaporAccountDisableOperatorRoutes(
                authenticator: try .init(base64EncodedBearerToken: token), service: service
            ).register(on: app)
            let valid = AccountDisableHTTPRequest(operationID: UUID(), userID: "00000000-0000-0000-0000-000000000983", reason: .userRequested)
            try await app.testing { client in
                let response = try await client.send(.post, to: "internal/api/accounts/disable", beforeSend: { request in
                try request.content.encode(valid)
            })
                #expect(response.status == .unauthorized)
            }
            let malformed = AccountDisableHTTPRequest(operationID: UUID(), userID: "not-a-uuid", reason: .userRequested)
            try await app.testing { client in
                let response = try await client.send(.post, headers: [.authorization: "Bearer \(token)"], to: "internal/api/accounts/disable", beforeSend: { request in
                try request.content.encode(malformed)
            })
                #expect(response.status == .badRequest)
            }
            #expect(await service.receivedCommand() == nil)
        }
    }
}

private actor AccountDisableRouteService: AccountDisabling {
    private var command: AccountDisableCommand?
    private var outcome: AccountDisableOutcome = .disabled(disabledAt: Date(timeIntervalSince1970: 1_750_000_000))

    private var failure: AccountDisableError?

    func setOutcome(_ outcome: AccountDisableOutcome) { self.outcome = outcome; failure = nil }
    func setFailure(_ error: AccountDisableError) { failure = error }

    func disable(_ command: AccountDisableCommand) throws -> AccountDisableOutcome {
        self.command = command
        if let failure { throw failure }
        return outcome
    }

    func receivedCommand() -> AccountDisableCommand? { command }
}
