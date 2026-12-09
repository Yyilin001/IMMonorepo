@testable import IMServerApplication
@testable import IMServerContracts
import Crypto
import FluentKit
import FluentPostgresDriver
import Foundation
import HTTPTypes
#if os(macOS)
import Darwin
#endif
import IMCore
import IMActorContracts
import IMServerHTTP
import PostgresNIO
@testable import IMServer
@testable import IMServerInfrastructure
import SQLKit
import Synchronization
import Testing
import Vapor
import VaporTesting


extension PostgresRoomWriteStoreIntegrationTests {
    @Test("registration cancellation serializes before, after and concurrently with issuance", arguments: ["before", "after", "race"])
    func registrationCancellationOrdering(order: String) async throws {
        try await withRoomWriteSchema(maxConnectionsPerEventLoop: 2) { resources, sql in
            try await SchemaReadiness.verify(database: resources.database(.psql))
            let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
            let key = try AccessTokenHMACKey(rawBytes: Data(repeating: 0x61, count: 32))
            let issuer = try PostgresDeviceCredentialService(database: resources.database(.psql), tokenHMACKey: key,
                replayEnvelopeKey: .init(rawBytes: Data(repeating: 0x62, count: 32)), now: { start })
            let cancellation = try DeviceRegistrationCancellation(deviceID: DeviceID(UUID().uuidString), operationID: UUID(),
                proof: .generate(), issueBeforeMilliseconds: Int64(start.timeIntervalSince1970 * 1_000) + 60_000)
            let request = try CancellableDeviceRegistration(registration: .init(userID: UserID(UUID().uuidString),
                deviceID: cancellation.deviceID, operationID: cancellation.operationID), cancellation: cancellation)
            let canceller = PostgresDeviceRegistrationCancellationService(database: resources.database(.psql), now: { start })
            let result: DeviceRegistrationOutcome
            if order == "before" {
                #expect(try await canceller.cancel(cancellation) == .applied)
                result = try await issuer.register(request)
                #expect(result == .deviceUnavailable)
            } else if order == "after" {
                // The client need not receive or decode this committed result.
                result = try await issuer.register(request)
                #expect(try await canceller.cancel(cancellation) == .applied)
            } else {
                async let issue = issuer.register(request)
                async let cancel = canceller.cancel(cancellation)
                let (issued, cancelled) = try await (issue, cancel)
                result = issued
                #expect(cancelled == .applied)
            }
            #expect(try await canceller.cancel(cancellation) == .idempotent)
            #expect(try await issuer.register(request) == .deviceUnavailable)
            if case .issued(let credentials) = result {
                await #expect(throws: GatewayAuthenticationError.unauthenticated) {
                    _ = try await PostgresGatewayAuthenticator(database: resources.database(.psql), tokenKey: key, now: { start })
                        .authenticateSession(accessToken: credentials.accessToken, deviceID: credentials.deviceID)
                }
                #expect(try await count("im.device_revocation_events", on: sql) == 1)
            } else {
                #expect(result == .deviceUnavailable)
                #expect(try await count("im.auth_devices", on: sql) == 0)
            }
            #expect(try await count("im.device_access_tokens WHERE revoked_at IS NULL", on: sql) == 0)
            #expect(try await count("im.device_refresh_sessions WHERE revoked_at IS NULL", on: sql) == 0)
            #expect(try await count("im.device_registration_cancellations WHERE cancelled_at IS NOT NULL", on: sql) == 1)
        }
    }

    @Test("registration cancellation proof isolates identity, survives issue deadline, and rolls back with revocation")
    func registrationCancellationIsolationAndRollback() async throws {
        try await withRoomWriteSchema(maxConnectionsPerEventLoop: 2) { resources, sql in
            let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
            let issuer = try PostgresDeviceCredentialService(database: resources.database(.psql), tokenHMACKey: .init(rawBytes: Data(repeating: 0x63, count: 32)),
                replayEnvelopeKey: .init(rawBytes: Data(repeating: 0x64, count: 32)), maximumSessionLifetime: 120, now: { start })
            let cancellation = try DeviceRegistrationCancellation(deviceID: DeviceID(UUID().uuidString), operationID: UUID(),
                proof: .generate(), issueBeforeMilliseconds: Int64(start.timeIntervalSince1970 * 1_000) + 60_000)
            let user = try UserID(UUID().uuidString)
            let trusted = TrustedDeviceRegistration(userID: user, deviceID: cancellation.deviceID, operationID: cancellation.operationID)
            let request = try CancellableDeviceRegistration(registration: trusted, cancellation: cancellation)
            guard case .issued(let issued) = try await issuer.register(request) else { Issue.record("expected issuance"); return }
            #expect(try await issuer.register(request) == .idempotent(issued))
            let canceller = PostgresDeviceRegistrationCancellationService(database: resources.database(.psql), now: { start })
            let altered = try [
                DeviceRegistrationCancellation(deviceID: cancellation.deviceID, operationID: cancellation.operationID, proof: .generate(), issueBeforeMilliseconds: cancellation.issueBeforeMilliseconds),
                DeviceRegistrationCancellation(deviceID: cancellation.deviceID, operationID: UUID(), proof: cancellation.proof, issueBeforeMilliseconds: cancellation.issueBeforeMilliseconds),
                DeviceRegistrationCancellation(deviceID: DeviceID(UUID().uuidString), operationID: cancellation.operationID, proof: cancellation.proof, issueBeforeMilliseconds: cancellation.issueBeforeMilliseconds),
                DeviceRegistrationCancellation(deviceID: cancellation.deviceID, operationID: cancellation.operationID, proof: cancellation.proof, issueBeforeMilliseconds: cancellation.issueBeforeMilliseconds + 1_000)
            ]
            for changed in altered { #expect(try await canceller.cancel(changed) == .applied) }
            #expect(try await count("im.auth_devices WHERE revoked_at IS NULL", on: sql) == 1)
            #expect(try await issuer.register(request) == .idempotent(issued))
            let unknownProof = try DeviceRegistrationCancellation(deviceID: cancellation.deviceID, operationID: cancellation.operationID,
                proof: .generate(), issueBeforeMilliseconds: cancellation.issueBeforeMilliseconds)
            #expect(try await issuer.register(CancellableDeviceRegistration(registration: trusted, cancellation: unknownProof)) == .idempotencyConflict)
            let stranger = TrustedDeviceRegistration(userID: try UserID(UUID().uuidString), deviceID: cancellation.deviceID, operationID: cancellation.operationID)
            #expect(try await issuer.register(CancellableDeviceRegistration(registration: stranger, cancellation: cancellation)) == .idempotencyConflict)
            let device = try #require(UUID(uuidString: cancellation.deviceID.rawValue))
            try await sql.raw("INSERT INTO im.push_device_endpoints(device_id,provider,environment,endpoint_generation,encrypted_token,updated_at) VALUES (\(bind: device),'apns','development',\(bind: UUID()),'synthetic-token',\(bind: start))").run()
            try await sql.raw("CREATE FUNCTION im.test_cancel_rollback() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'synthetic cancellation rollback'; END $$").run()
            try await sql.raw("CREATE TRIGGER test_cancel_rollback AFTER INSERT ON im.device_revocation_events FOR EACH ROW EXECUTE FUNCTION im.test_cancel_rollback()").run()
            let late = PostgresDeviceRegistrationCancellationService(database: resources.database(.psql), now: { start.addingTimeInterval(90) })
            await #expect(throws: (any Error).self) { try await late.cancel(cancellation) }
            #expect(try await count("im.device_registration_cancellations WHERE user_id IS NOT NULL AND cancelled_at IS NOT NULL", on: sql) == 0)
            #expect(try await count("im.device_access_tokens WHERE revoked_at IS NULL", on: sql) == 1)
            #expect(try await count("im.device_refresh_sessions WHERE revoked_at IS NULL", on: sql) == 1)
            #expect(try await count("im.push_device_endpoints WHERE disabled_at IS NULL", on: sql) == 1)
            try await sql.raw("DROP TRIGGER test_cancel_rollback ON im.device_revocation_events").run()
            #expect(try await late.cancel(cancellation) == .applied)
            #expect(try await late.cancel(cancellation) == .idempotent)
            #expect(try await count("im.push_device_endpoints WHERE disabled_at IS NOT NULL", on: sql) == 1)
            #expect(try await count("im.device_revocation_events", on: sql) == 1)
            let expired = try DeviceRegistrationCancellation(deviceID: DeviceID(UUID().uuidString), operationID: UUID(), proof: .generate(), issueBeforeMilliseconds: cancellation.issueBeforeMilliseconds)
            #expect(try await late.cancel(expired) == .expired)
            let expiredRequest = try CancellableDeviceRegistration(registration: .init(userID: user, deviceID: expired.deviceID, operationID: expired.operationID), cancellation: expired)
            let lateIssuer = try PostgresDeviceCredentialService(database: resources.database(.psql), tokenHMACKey: .init(rawBytes: Data(repeating: 0x63, count: 32)),
                replayEnvelopeKey: .init(rawBytes: Data(repeating: 0x64, count: 32)), now: { start.addingTimeInterval(90) })
            #expect(try await lateIssuer.register(expiredRequest) == .deviceUnavailable)
            #expect(try await count("im.device_registration_cancellations", on: sql) == 5)
        }
    }

    @Test("cancellation authority and issued credentials share the same commit")
    func registrationCancellationIssuanceRollback() async throws {
        try await withRoomWriteSchema(maxConnectionsPerEventLoop: 2) { resources, sql in
            let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
            let issuer = try PostgresDeviceCredentialService(database: resources.database(.psql), tokenHMACKey: .init(rawBytes: Data(repeating: 0x65, count: 32)),
                replayEnvelopeKey: .init(rawBytes: Data(repeating: 0x66, count: 32)), now: { start })
            let cancellation = try DeviceRegistrationCancellation(deviceID: DeviceID(UUID().uuidString), operationID: UUID(),
                proof: .generate(), issueBeforeMilliseconds: Int64(start.timeIntervalSince1970 * 1_000) + 60_000)
            let request = try CancellableDeviceRegistration(registration: .init(userID: UserID(UUID().uuidString),
                deviceID: cancellation.deviceID, operationID: cancellation.operationID), cancellation: cancellation)
            try await sql.raw("CREATE FUNCTION im.test_cancel_binding_rollback() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'synthetic binding rollback'; END $$").run()
            try await sql.raw("CREATE TRIGGER test_cancel_binding_rollback AFTER INSERT ON im.device_registration_cancellations FOR EACH ROW EXECUTE FUNCTION im.test_cancel_binding_rollback()").run()
            await #expect(throws: (any Error).self) { try await issuer.register(request) }
            for table in ["auth_devices", "device_access_tokens", "device_refresh_sessions", "device_credential_operations", "device_revocation_capabilities", "device_registration_cancellations", "device_registration_rate_limits"] {
                #expect(try await count("im." + table, on: sql) == 0)
            }
            try await sql.raw("DROP TRIGGER test_cancel_binding_rollback ON im.device_registration_cancellations").run()
            guard case .issued = try await issuer.register(request) else { Issue.record("expected safe retry"); return }
            #expect(try await count("im.device_registration_cancellations WHERE user_id IS NOT NULL", on: sql) == 1)
            try await SchemaReadiness.verify(database: resources.database(.psql))
            try await sql.raw("DROP INDEX im.registration_cancellation_issued_device_idx").run()
            await #expect(throws: SchemaReadinessError.unavailableTable("im.device_registration_cancellations[proof-bound]")) {
                try await SchemaReadiness.verify(database: resources.database(.psql))
            }
            try await sql.raw("CREATE UNIQUE INDEX registration_cancellation_issued_device_idx ON im.device_registration_cancellations(device_id) WHERE user_id IS NOT NULL").run()
            try await sql.raw("ALTER TABLE im.device_registration_cancellations DROP CONSTRAINT registration_cancellation_binding").run()
            try await sql.raw("ALTER TABLE im.device_registration_cancellations ADD CONSTRAINT registration_cancellation_binding CHECK (true)").run()
            await #expect(throws: SchemaReadinessError.unavailableTable("im.device_registration_cancellations[proof-bound]")) {
                try await SchemaReadiness.verify(database: resources.database(.psql))
            }
        }
    }

    @Test("revoke-only capability survives rotation, isolates sessions and commits atomically")
    func deviceRevocationCapabilityIsolation() async throws {
        guard let databaseURL = ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_URL"],
              ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1" else { return }
        let resources = makeDatabaseTestResources()
        let app = try await Application(.testing)
        do {
            resources.databases.use(try .postgres(url: databaseURL, maxConnectionsPerEventLoop: 2), as: .psql, isDefault: true)
            let sql = try #require(resources.database(.psql) as? any SQLDatabase)
            guard (try await sql.raw("SELECT to_regnamespace('im') IS NOT NULL AS exists").first(decoding: ExistsRow.self))?.exists == false else { throw TestConfigurationError.schemaAlreadyExists }
            try await installSchema(on: sql)
            try await SchemaReadiness.verify(database: resources.database(.psql))
            let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
            let key = try AccessTokenHMACKey(rawBytes: Data(repeating: 0x73, count: 32))
            let replayKey = try CredentialReplayEnvelopeKey(rawBytes: Data(repeating: 0x74, count: 32))
            let issuer = try PostgresDeviceCredentialService(database: resources.database(.psql), tokenHMACKey: key,
                replayEnvelopeKey: replayKey, maximumSessionLifetime: 120, now: { start })
            try await sql.raw("CREATE FUNCTION im.test_abort_complete_credential_issue() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'synthetic issue rollback'; END $$").run()
            try await sql.raw("CREATE TRIGGER test_abort_complete_credential_issue AFTER INSERT ON im.device_credential_operations FOR EACH ROW EXECUTE FUNCTION im.test_abort_complete_credential_issue()").run()
            await #expect(throws: (any Error).self) {
                try await issuer.register(.init(userID: .init(uuid: UUID()), deviceID: .init(uuid: UUID()), operationID: UUID()))
            }
            for table in ["auth_devices", "device_revocation_capabilities", "device_refresh_sessions", "device_access_tokens", "device_credential_operations"] {
                #expect(try await count("im." + table, on: sql) == 0)
            }
            try await sql.raw("DROP TRIGGER test_abort_complete_credential_issue ON im.device_credential_operations").run()
            let user = UserID(uuid: UUID()), oldDevice = DeviceID(uuid: UUID()), newDevice = DeviceID(uuid: UUID())
            let registrationOperation = UUID()
            guard case .issued(let old) = try await issuer.register(.init(userID: user, deviceID: oldDevice, operationID: registrationOperation)),
                  case .issued(let new) = try await issuer.register(.init(userID: user, deviceID: newDevice, operationID: UUID()))
            else { throw DeviceCredentialServiceError.unavailable }
            let capability = IssuedDeviceRevocationCapability(credential: old.revocationCredential, expiresAt: old.revocationCredentialExpiresAt)
            let newCapability = IssuedDeviceRevocationCapability(credential: new.revocationCredential, expiresAt: new.revocationCredentialExpiresAt)
            #expect(capability.expiresAt == start.addingTimeInterval(720))
            #expect(capability.credential != newCapability.credential)
            guard case .idempotent(let replayed) = try await issuer.register(.init(userID: user, deviceID: oldDevice, operationID: registrationOperation)) else { throw DeviceCredentialServiceError.unavailable }
            let completeReplay = replayed == old
            #expect(completeReplay)
            let mismatchedProofRejected = try await issuer.refresh(.init(userID: user, deviceID: oldDevice,
                refreshCredential: old.refreshCredential, revocationCredential: new.revocationCredential, operationID: UUID())) == .terminalRejection
            #expect(mismatchedProofRejected)

            let oldUUID = try #require(UUID(uuidString: oldDevice.rawValue))
            let newUUID = try #require(UUID(uuidString: newDevice.rawValue))
            // SQL never receives the plaintext credential, including assertions.
            #expect(try await count("im.device_revocation_capabilities WHERE length(credential_digest) = 64", on: sql) == 2)
            let gateway = PostgresGatewayAuthenticator(database: resources.database(.psql), tokenKey: key, now: { start })
            await #expect(throws: GatewayAuthenticationError.unauthenticated) {
                try await gateway.authenticateSession(accessToken: capability.credential.rawValue, deviceID: oldDevice)
            }
            let deniedRefresh = try await issuer.refresh(.init(userID: user, deviceID: oldDevice,
                refreshCredential: capability.credential.rawValue, revocationCredential: capability.credential, operationID: UUID())) == .terminalRejection
            #expect(deniedRefresh)
            _ = try await gateway.authenticateSession(accessToken: old.accessToken, deviceID: oldDevice)
            guard case .rotated(let rotated) = try await issuer.refresh(.init(userID: user, deviceID: oldDevice,
                refreshCredential: old.refreshCredential, revocationCredential: old.revocationCredential, operationID: UUID())) else { throw DeviceCredentialServiceError.unavailable }
            #expect(rotated.revocationCredential == old.revocationCredential)
            #expect(rotated.revocationCredentialExpiresAt == old.revocationCredentialExpiresAt)
            let service = PostgresDeviceSessionService(database: resources.database(.psql), now: { start.addingTimeInterval(1) })
            let proof = Data(repeating: 0x42, count: 32).base64EncodedString()
            app.middleware.use(AccountEdgeAuthenticationMiddleware(secret: try .init(base64Encoded: proof)))
            app.middleware.use(AccountEdgeClientRateLimitMiddleware(
                limiter: PostgresAccountEdgeClientRateLimiter(database: resources.database(.psql),
                    policy: try .init(maximumRequests: 4, window: 60),
                    key: try .init(base64Encoded: Data(repeating: 0x43, count: 32).base64EncodedString()), now: { start }),
                limitedPaths: [VaporDeviceRevocationCapabilityRoutes.path]))
            VaporDeviceRevocationCapabilityRoutes(service: service).register(on: app)
            func http(_ body: Data, expected: HTTPResponse.Status, edge: Bool = true) async throws {
                try await app.testing { client in
                    let response = try await client.send(.post, to: URI(string: VaporDeviceRevocationCapabilityRoutes.path), beforeSend: { request in
                    if edge {
                        request.headers[AccountEdgeAuthenticationMiddleware.headerName] = proof
                        request.headers[AccountEdgeAuthenticationMiddleware.clientAddressHeaderName] = "192.0.2.19"
                    }
                    request.headers.contentType = .json
                    request.body = .init(data: body)
                    })
                    #expect(response.status == expected)
                    if expected != .forbidden {
                        #expect(response.headers[.cacheControl] == "no-store")
                        #expect((try await response.body.data() ?? Data()).isEmpty)
                    }
                    if expected == .tooManyRequests { #expect(response.headers[.retryAfter] == "60") }
                }
            }
            let httpOperation = UUID()
            let httpBody = try JSONEncoder().encode(DeviceRevocationCapabilityHTTPRequest(credential: capability.credential, operationID: httpOperation))
            try await http(httpBody, expected: .forbidden, edge: false)
            let forgedTarget = try JSONSerialization.data(withJSONObject: ["credential": capability.credential.rawValue, "operationID": UUID().uuidString, "deviceID": newDevice.rawValue])
            try await http(forgedTarget, expected: .badRequest)
            let unknownBody = try JSONEncoder().encode(DeviceRevocationCapabilityHTTPRequest(credential: .generate(), operationID: UUID()))
            try await http(unknownBody, expected: .unauthorized)
            #expect(try await service.redeem(.generate(), operationID: UUID()) == .invalidCredential)
            // Reusing a device ID after changing its session incarnation cannot
            // make a retained capability target the replacement session.
            try await sql.raw("UPDATE im.auth_devices SET created_at = created_at + interval '1 second' WHERE device_id = \(bind: oldUUID)").run()
            #expect(try await service.redeem(capability.credential, operationID: UUID()) == .invalidCredential)
            try await sql.raw("UPDATE im.auth_devices SET created_at = created_at - interval '1 second' WHERE device_id = \(bind: oldUUID)").run()
            try await sql.raw("UPDATE im.auth_devices SET session_expires_at = session_expires_at + interval '1 second' WHERE device_id = \(bind: oldUUID)").run()
            #expect(try await service.redeem(capability.credential, operationID: UUID()) == .invalidCredential)
            try await sql.raw("UPDATE im.auth_devices SET session_expires_at = session_expires_at - interval '1 second' WHERE device_id = \(bind: oldUUID)").run()
            try await sql.raw("INSERT INTO im.push_device_endpoints(device_id, provider, environment, endpoint_generation, encrypted_token, updated_at) VALUES (\(bind: oldUUID), 'apns', 'development', \(bind: UUID()), 'synthetic-sealed-token', \(bind: start))").run()
            try await sql.raw("CREATE FUNCTION im.test_reject_capability_commit() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'synthetic rollback'; END $$").run()
            try await sql.raw("CREATE TRIGGER test_reject_capability_commit AFTER INSERT ON im.device_session_operations FOR EACH ROW EXECUTE FUNCTION im.test_reject_capability_commit()").run()
            try await http(httpBody, expected: .serviceUnavailable)
            #expect(try await count("im.auth_devices WHERE revoked_at IS NOT NULL", on: sql) == 0)
            #expect(try await count("im.device_access_tokens WHERE revoked_at IS NOT NULL", on: sql) == 0)
            #expect(try await count("im.device_refresh_sessions WHERE revoked_at IS NOT NULL", on: sql) == 0)
            #expect(try await count("im.push_device_endpoints WHERE disabled_at IS NOT NULL", on: sql) == 0)
            #expect(try await count("im.device_revocation_events", on: sql) == 0)
            try await sql.raw("DROP TRIGGER test_reject_capability_commit ON im.device_session_operations").run()
            let operation = UUID()
            let outcomes = try await withThrowingTaskGroup(of: DeviceRevocationCapabilityOutcome.self) { group in
                for _ in 0..<10 { group.addTask { try await service.redeem(capability.credential, operationID: operation) } }
                var values: [DeviceRevocationCapabilityOutcome] = []
                for try await value in group { values.append(value) }
                return values
            }
            #expect(outcomes.filter { $0 == .applied }.count == 1)
            #expect(outcomes.filter { $0 == .idempotent }.count == 9)
            let retryBody = try JSONEncoder().encode(DeviceRevocationCapabilityHTTPRequest(credential: capability.credential, operationID: operation))
            try await http(retryBody, expected: .noContent)
            let limitedBody = try JSONEncoder().encode(DeviceRevocationCapabilityHTTPRequest(credential: newCapability.credential, operationID: UUID()))
            try await http(limitedBody, expected: .tooManyRequests)

            #expect(try await service.redeem(newCapability.credential, operationID: operation) == .operationConflict)
            _ = try await gateway.authenticateSession(accessToken: new.accessToken, deviceID: newDevice)
            for token in [old.accessToken, rotated.accessToken] {
                await #expect(throws: GatewayAuthenticationError.unauthenticated) {
                    try await gateway.authenticateSession(accessToken: token, deviceID: oldDevice)
                }
            }
            #expect(try await count("im.device_revocation_events", on: sql) == 1)
            #expect(try await count("im.device_session_operations", on: sql) == 1)
            #expect(try await count("im.push_device_endpoints WHERE disabled_at IS NOT NULL", on: sql) == 1)
            // Different authentication key does not enter the redemption boundary.
            let rotatedKey = try AccessTokenHMACKey(rawBytes: Data(repeating: 0x75, count: 32))
            let rotatedGateway = PostgresGatewayAuthenticator(database: resources.database(.psql), tokenKey: rotatedKey, now: { start })
            await #expect(throws: GatewayAuthenticationError.unauthenticated) {
                try await rotatedGateway.authenticateSession(accessToken: new.accessToken, deviceID: newDevice)
            }
            let expired = PostgresDeviceSessionService(database: resources.database(.psql), now: { capability.expiresAt })
            #expect(try await expired.redeem(newCapability.credential, operationID: UUID()) == .expired)
            #expect(try await expired.redeem(capability.credential, operationID: operation) == .expired)
            #expect(try await count("im.auth_devices WHERE revoked_at IS NULL", on: sql) == 1)
            let purged = try await ControlPlaneHousekeepingWorker(
                store: PostgresControlPlaneHousekeepingStore(database: resources.database(.psql)),
                now: { start.addingTimeInterval(700) }
            ).runOnce(limit: 256)
            #expect(purged.purgedExpiredCredentialReplayRows == 3)
            #expect(try await count("im.device_credential_operations", on: sql) == 0)
            #expect(try await count("im.device_revocation_capabilities", on: sql) == 2)
            // The grace period supports server cleanup after ordinary expiry,
            // even when ordinary account authentication has been disabled.
            let userUUID = try #require(UUID(uuidString: user.rawValue))
            try await sql.raw("INSERT INTO im.account_disables(user_id, operation_id, reason, operator_principal, disabled_at) VALUES (\(bind: userUUID), \(bind: UUID()), 'user_requested', 'capability-test', \(bind: start))").run()
            try await sql.raw("UPDATE im.auth_devices SET revoked_at = \(bind: start) WHERE device_id = \(bind: newUUID)").run()
            let grace = PostgresDeviceSessionService(database: resources.database(.psql), now: { capability.expiresAt.addingTimeInterval(-1) })
            #expect(try await grace.redeem(newCapability.credential, operationID: UUID()) == .applied)
            #expect(try await count("im.device_revocation_events", on: sql) == 2)
            #expect(try await count("im.device_access_tokens WHERE revoked_at IS NOT NULL", on: sql) == 3)
            #expect(try await count("im.device_refresh_sessions WHERE revoked_at IS NOT NULL", on: sql) == 2)
            // Schema marker alone cannot certify a lost safety constraint.
            try await sql.raw("ALTER TABLE im.device_revocation_capabilities DROP CONSTRAINT device_revocation_capability_expiry").run()
            await #expect(throws: (any Error).self) { try await SchemaReadiness.verify(database: resources.database(.psql)) }
            try await sql.raw("DROP SCHEMA im CASCADE").run()
            try await app.shutdown(); try await resources.shutdown()
        } catch {
            if let sql = resources.database(.psql) as? any SQLDatabase { try? await sql.raw("DROP SCHEMA IF EXISTS im CASCADE").run() }
            try? await app.shutdown(); try? await resources.shutdown()
            throw error
        }
    }

    @Test("edit and room policy changes serialize authorization at commit", arguments: [
        "freeze", "mute", "moderation-remove", "membership-remove", "permission", "demote"
    ], ["standard-edit-first", "standard-policy-first", "hybrid-edit-first", "hybrid-policy-first"])
    func editPolicyCommitOrdering(restriction: String, schedule: String) async throws {
        // The blocker, both real service transactions, and the observer
        // must each have a connection while the commit order is fenced.
        try await withRoomWriteSchema(maxConnectionsPerEventLoop: 4) { resources, sql in
            let mode: GroupCapacityClass = schedule.hasPrefix("hybrid") ? .large : .standard
            let editFirst = schedule.contains("edit-first")
            try await seedRoom(capacityClass: mode, on: sql)
            try await sql.raw("UPDATE im.room_memberships SET role='owner' WHERE user_id=\(bind: memberTwoUUID)").run()
            try await sql.raw("UPDATE im.group_rooms SET owner_user_id=\(bind: memberTwoUUID)").run()
            if restriction == "demote" {
                // Role commands require an initialized positive membership revision.
                try await sql.raw("UPDATE im.rooms SET membership_revision=1 WHERE room_id=\(bind: roomUUID)").run()
                try await sql.raw("UPDATE im.room_memberships SET role='admin' WHERE user_id=\(bind: senderUUID)").run()
                try await sql.raw("INSERT INTO im.group_role_permissions (room_id, role, permission) VALUES (\(bind: roomUUID), 'member', 'invite_members')").run()
            }
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try CapacityProfile(id: "standard", limits: .init(maxEligibleMembers: 10, maxCommandsPerWindow: 10,    retryAfterSeconds: 3))
            let send = SendMessageService(store: PolicyAuthorizedTestWriteStore(database: resources.database(.psql), controlDatabase: resources.database(.psql),
                store: PostgresRoomWriteStore(database: resources.database(.psql)), shardID: "room-a", epoch: 0), capacityProfile: profile, limits: try .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let message) = try await send.send(.init(roomID: roomID, actorUserID: senderID, clientMessageID: clientMessageID, text: "original")) else { throw RoomWriteStoreError.corruptPersistenceState }
            let request = AuthenticatedMessageEdit(roomID: roomID, actorUserID: senderID, operationID: .init(uuid: UUID()), messageID: message.messageID, expectedMessageRevision: 1, text: "committed edit")
            let owner = UserID(uuid: memberTwoUUID)
            let mutation = UUID()
            @Sendable func boundEdit(_ input:AuthenticatedMessageEdit) async throws -> MessageMutationRecoveryResult {
                let frozen=try MessageEditOperationCommand(command:.init(roomID:input.roomID,actorUserID:input.actorUserID,operationID:input.operationID,messageID:input.messageID,expectedMessageRevision:input.expectedMessageRevision,text:input.text,maximumUTF8Bytes:64),firstSubmissionDeadlineMilliseconds:UInt64(now.timeIntervalSince1970*1000)+60_000)
                return try await withRoomActivation(database:resources.database(.psql),roomID:roomID) { token in
                    try await PostgresMessageMutationOperationStore(database:resources.database(.psql),contentReviewMode:.disabled,clock:{now.addingTimeInterval(1)}).edit(frozen,token:token,capacityProfile:profile,eventID:.init(uuid:UUID()),now:now.addingTimeInterval(1),maximumUTF8Bytes:64)
                }
            }
            @Sendable func run(_ editing: Bool) async throws -> String {
                if editing {
                    guard case .receipt(let receipt)=try await boundEdit(request) else { throw MessageEditStoreError.corruptPersistenceState }
                    switch receipt.outcome {
                    case .committed(let value):
                        #expect(value.messageRevision == 2 && value.roomSequence == 2)
                        return "edited"
                    case .rejected(.permissionDenied):return "denied"
                    default:throw MessageEditStoreError.corruptPersistenceState
                    }
                }
                if restriction == "permission" || restriction == "demote" {
                    let controls = GroupCapabilitiesService(store: PostgresGroupCapabilitiesStore(database: resources.database(.psql)), capacityProfile: profile, now: { now.addingTimeInterval(1) })
                    if restriction == "permission" {
                        guard case .applied = try await controls.setRolePermissions(actorUserID: owner, command: .init(operationID: .init(uuid: mutation), roomID: roomID, role: .member, permissions: [], expectedRevision: 1)) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
                    } else {
                        guard case .applied = try await controls.changeMemberRole(actorUserID: owner, command: .init(operationID: .init(uuid: mutation), roomID: roomID, targetUserID: senderID, role: .member, expectedMembershipRevision: 1)) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
                    }
                } else if restriction == "membership-remove" {
                    let database = resources.database(.psql)
                    let memberships = PostgresMembershipOperationStore(database: database, clock: { now.addingTimeInterval(1) })
                    let snapshot = try await PostgresMembershipIdentitySnapshotValidator(database: database).snapshot(actorUserID: owner, targetUserID: senderID)
                    try await withRoomActivation(database: database, roomID: roomID) { token in
                        let intent = try MembershipIntent(roomID: roomID, actorUserID: owner, operationID: .init(uuid: mutation),
                            targetUserID: senderID, action: .remove, expectedMembershipRevision: 0,
                            confirmedUntilMilliseconds: UInt64(now.timeIntervalSince1970 * 1000) + 120_000)
                        guard case .admitted(let admission) = try await memberships.admit(intent, identitySnapshot: snapshot, token: token) else { throw MembershipOperationValidationError.invalidAdmission }
                        let command = try MembershipOperationCommand(intent: intent, admission: admission)
                        guard case .receipt(let receipt) = try await memberships.submit(command, token: token,
                            capacityProfile: profile, eventID: .init(uuid: UUID()), identitySnapshot: snapshot),
                            case .changed = receipt.outcome else { throw MembershipOperationValidationError.invalidReceipt }
                    }
                } else {
                    let store = PostgresModerationStore(database: resources.database(.psql))
                    let result: ModerationOutcome
                    if restriction == "freeze" {
                        let safety = TrustedSafetyModerationService(store: store, safetyActorUserID: owner, capacityProfile: profile, now: { now.addingTimeInterval(1) })
                        result = try await safety.apply(TrustedSafetyRoomControl(roomID: roomID, operationID: .init(uuid: mutation), action: .freezeRoom, reasonCode: .init("abuse_spam")))
                    } else {
                        result = try await applyAdmittedMemberFixture(database:resources.database(.psql),command:.init(roomID: roomID, actorUserID: owner, operationID: .init(uuid: mutation), action: restriction == "mute" ? .muteMember : .removeMember, targetUserID: senderID, muteUntil: restriction == "mute" ? now.addingTimeInterval(300) : nil, reasonCode: .init("abuse_spam")),profile:profile,eventID:.init(uuid:UUID()),now:now.addingTimeInterval(1))
                    }
                    guard case .applied = result else { throw ModerationStoreError.corruptPersistenceState }
                }
                return "policy"
            }
            // Both real services have acquired the room lock before their
            // sequence update reaches this test-only trigger. The advisory
            // gate controls commit order without replacing policy writes.
            try await sql.raw("""
                CREATE FUNCTION im.test_hold_policy_commit() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN
                    IF NEW.room_sequence <> OLD.room_sequence THEN
                        PERFORM pg_advisory_xact_lock(731620499);
                    END IF;
                    RETURN NEW;
                END; $$
                """).run()
            try await sql.raw("CREATE TRIGGER test_hold_policy_commit BEFORE UPDATE ON im.rooms FOR EACH ROW EXECUTE FUNCTION im.test_hold_policy_commit()").run()
            let gate = PostgreSQLTransactionGate()
            let blocker = Task {
                try await resources.database(.psql).transaction { transaction in
                    let locked = try #require(transaction as? any SQLDatabase)
                    try await locked.raw("SELECT pg_advisory_xact_lock(731620499)").run()
                    await gate.holdTransaction()
                }
            }
            await gate.waitUntilHeld()
            var first: Task<String, Error>?
            var second: Task<String, Error>?
            do {
                first = Task { try await run(editFirst) }
                try await waitForAdvisoryWaiters(1, on: sql)
                let firstPID = try #require(try await sql.raw("SELECT pid::bigint AS value FROM pg_locks WHERE locktype='advisory' AND NOT granted AND classid=0 AND objid=731620499").first(decoding: CountRow.self)?.value)
                second = Task { try await run(!editFirst) }
                var blocked = false
                for _ in 0..<300 {
                    if ["mute", "moderation-remove", "membership-remove"].contains(restriction) {
                        // These operations share the real native room lane.
                        // The second admitted call waits before opening SQL.
                        blocked = await DatabaseRoomActorTestRuntime.shared.admittedCommandCount(shardID: "room-a") >= 2
                    } else {
                        blocked = try await sql.raw("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND \(bind: firstPID)::integer=ANY(pg_blocking_pids(pid))) AS exists").first(decoding: ExistsRow.self)?.exists == true
                    }
                    if blocked { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(blocked, "second service must wait in its native lane or SQL lock behind the first transaction")
                await gate.releaseTransaction()
                try await blocker.value
                #expect(try await first?.value == (editFirst ? "edited" : "policy"))
                #expect(try await second?.value == (editFirst ? "policy" : "denied"))
            } catch {
                first?.cancel(); second?.cancel()
                await gate.releaseTransaction()
                _ = try? await blocker.value
                _ = try? await first?.value
                _ = try? await second?.value
                throw error
            }
            let before = try await directWriteArtifactCounts(sql: sql)
            guard case .receipt(let replay)=try await boundEdit(request) else { throw MessageEditStoreError.corruptPersistenceState }
            if editFirst {
                guard case .committed(let applied)=replay.outcome else { throw MessageEditStoreError.corruptPersistenceState }
                #expect(applied.messageRevision == 2 && applied.roomSequence == 2)
            } else { #expect(replay.outcome == .rejected(.permissionDenied)) }
            guard case .receipt(let denied)=try await boundEdit(.init(roomID:roomID,actorUserID:senderID,operationID:.init(uuid:UUID()),messageID:message.messageID,expectedMessageRevision:editFirst ? 2:1,text:"denied after policy")) else { throw MessageEditStoreError.corruptPersistenceState }
            #expect(denied.outcome == .rejected(.permissionDenied))
            #expect(try await directWriteArtifactCounts(sql: sql) == before)
            let persisted = try #require(try await sql.raw("SELECT text_body, content_revision FROM im.messages WHERE message_id=\(bind: message.messageID.uuidValue!)").first(decoding: EditMessageStateRow.self))
            #expect(persisted.text == (editFirst ? "committed edit" : "original"))
            #expect(persisted.revision == (editFirst ? 2 : 1))
            #expect(try await count("im.message_mutation_receipts", on: sql) == 2)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.room_events WHERE event_type='message.edited'").first(decoding: CountRow.self)?.value == (editFirst ? 1 : 0))
            #expect(try await sql.raw("SELECT room_sequence AS value FROM im.rooms WHERE room_id=\(bind: roomUUID)").first(decoding: CountRow.self)?.value == (editFirst ? 3 : 2))
        }
    }

    private func mutateAcceptedMessage(database: any Database, room: RoomID, message: MessageID,
        operation: String, operationID: UUID, replay: Bool = false, expectedRevision: UInt64 = 1, text: String = "updated authority") async throws -> EventID {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let profile = try forwardImportTestProfile()
        return try await withRoomActivation(database: database, roomID: room) { token in
            if operation == "reaction" {
                let command = try MessageReactionOperationCommand(command: .init(roomID: room, actorUserID: senderID,
                    operationID: .init(uuid: operationID), messageID: message, reaction: "👍", action: .add),
                    expectedReactionRevision: 0, firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
                let result = try await PostgresMessageReactionOperationStore(database: database, clock: { now })
                    .change(command, token: token, capacityProfile: profile, eventID: .init(uuid: UUID()), now: now)
                guard case .receipt(let proof) = result, proof.validates(identity: try command.identity, fingerprint: try command.fingerprint),
                      case .committed(let value) = proof.outcome, let event = value.event else {
                    throw MessageReactionStoreError.corruptPersistenceState
                }
                return event.eventID
            }
            let store = PostgresMessageMutationOperationStore(database: database, contentReviewMode: .disabled, clock: { now })
            let result: MessageMutationRecoveryResult
            if operation == "edit" {
                let command = try MessageEditOperationCommand(command: .init(roomID: room, actorUserID: senderID,
                    operationID: .init(uuid: operationID), messageID: message, expectedMessageRevision: expectedRevision,
                    text: text, maximumUTF8Bytes: 64), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
                result = try await store.edit(command, token: token, capacityProfile: profile, eventID: .init(uuid: UUID()), now: now, maximumUTF8Bytes: 64)
            } else {
                let command = try MessageWithdrawalOperationCommand(command: .init(roomID: room, actorUserID: senderID,
                    operationID: .init(uuid: operationID), messageID: message, expectedMessageRevision: expectedRevision),
                    firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
                result = try await store.withdraw(command, token: token, capacityProfile: profile, eventID: .init(uuid: UUID()), now: now)
            }
            guard case .receipt(let proof) = result, case .committed(let value) = proof.outcome else {
                throw MessageEditStoreError.corruptPersistenceState
            }
            return value.eventID
        }
    }

    private func pinReferenceForTest(database: any Database, actor: UserID, command: PinnedMessageCommand,
        expectedRoomSequence: UInt64) async throws -> GroupCapabilityRecoveryResult {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let intent = try GroupCapabilityIntent(identity: .init(accountID: actor,
            scope: .message(command.roomID, command.messageID), operation: .pinnedMessage(command.operationID)),
            action: .pin(messageID: command.messageID, isPinned: command.isPinned, expectedRoomSequence: expectedRoomSequence),
            confirmedUntilMilliseconds: 1_750_000_120_000)
        return try await withRoomActivation(database: database, roomID: command.roomID) { token in
            let store = PostgresGroupCapabilityOperationStore(database: database, clock: { now })
            switch try await store.admit(intent, token: token) {
            case .admitted(let admission):
                return try await store.submit(.init(intent: intent, admission: admission), token: token,
                    capacityProfile: forwardImportTestProfile(), eventID: .init(uuid: UUID()))
            case .currentUnavailable(.current(.messageNotFound)): throw GroupCapabilitiesStoreError.messageNotFound
            case .currentUnavailable(.current(.messageWithdrawn)): throw GroupCapabilitiesStoreError.messageWithdrawn
            default: throw GroupCapabilitiesStoreError.corruptPersistenceState
            }
        }
    }

    /// Deliberate lost-proof injection in a disposable test schema only. Restore
    /// the protection before committing; production never mutates this ledger.
    private func removeAcceptanceForCorruptionTest(database: any Database, message: UUID) async throws {
        guard ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1" else { throw CancellationError() }
        try await database.transaction { tx in
            let sql = try #require(tx as? any SQLDatabase)
            try await sql.raw("ALTER TABLE im.message_send_completions DISABLE TRIGGER USER").run()
            try await sql.raw("DELETE FROM im.message_send_completions WHERE message_id=\(bind: message)").run()
            try await sql.raw("ALTER TABLE im.message_send_completions ENABLE TRIGGER USER").run()
        }
    }

    @Test("profile presentation revisions preserve maximum no-op and reject increment", arguments: ["alias", "nickname"], ["same-one", "change-one", "same-before-max", "change-before-max", "same-max", "change-max"])
    func profileMaximumRevision(_ kind: String, scenario: String) async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let change = scenario.hasPrefix("change")
            let starting: Int64 = scenario.hasSuffix("one") ? 1 : (scenario.hasSuffix("before-max") ? Int64.max-1 : Int64.max)
            let maximum = try #require(ProfileRevision(rawValue: UInt64(starting)))
            let exhausted = starting == Int64.max
            let target = UserID(uuid: memberTwoUUID), operation = UUID()
            if kind == "alias" {
                try await sql.raw("INSERT INTO im.user_relationships(lower_user_id,higher_user_id,state,requested_by_user_id,updated_at) VALUES (\(bind: senderUUID),\(bind: memberTwoUUID),'accepted',\(bind: senderUUID),\(bind: now))").run()
                try await sql.raw("INSERT INTO im.user_contact_aliases(owner_user_id,target_user_id,remark_name,revision,updated_at) VALUES (\(bind: senderUUID),\(bind: memberTwoUUID),'original',\(bind: starting),\(bind: now))").run()
            } else {
                try await sql.raw("INSERT INTO im.room_member_nicknames(room_id,user_id,nickname,revision,updated_at) VALUES (\(bind: roomUUID),\(bind: senderUUID),'original',\(bind: starting),\(bind: now))").run()
            }
            let store = PostgresProfilePresentationStore(database: database, nicknameCapacityProfile: try forwardImportTestProfile(), now: { now })
            func update(_ name: String, operationID: UUID) async throws -> ProfileRevision {
                if kind == "alias" {
                    return try await store.updateContactAlias(.init(ownerUserID: senderID, targetUserID: target, operationID: .init(uuid: operationID), expectedRevision: maximum, remarkName: name,firstSubmissionDeadlineMilliseconds:UInt64(Int64.max))).committedValue.revision
                }
                return try await store.updateOwnGroupNickname(.init(actorUserID: senderID, roomID: roomID, operationID: .init(uuid: operationID), expectedRevision: maximum, nickname: name,firstSubmissionDeadlineMilliseconds:UInt64(Int64.max))).committedValue.revision
            }
            let name = change ? "changed" : "original"
            let resultRevision = try #require(ProfileRevision(rawValue: UInt64(exhausted ? starting : starting+1)))
            if exhausted {
                await #expect(throws: ProfilePresentationError.revisionConflict(maximum)) { _ = try await update(name, operationID: operation) }
            } else {
                #expect(try await update(name, operationID: operation) == resultRevision)
                // A completed no-op still has a valid immutable replay result.
                #expect(try await update(name, operationID: operation) == resultRevision)
            }
            let table = kind == "alias" ? "user_contact_aliases" : "room_member_nicknames"
            let column = kind == "alias" ? "remark_name" : "nickname"
            #expect(try await sql.raw("SELECT \(unsafeRaw: column) AS value FROM im.\(unsafeRaw: table)").first(decoding: StringValueRow.self)?.value == (exhausted ? "original" : name))
            #expect(try await sql.raw("SELECT revision AS value FROM im.\(unsafeRaw: table)").first(decoding: CountRow.self)?.value == resultRevision.signedValue)
            let operations = kind == "alias" ? "contact_alias_operation_receipts" : "group_nickname_operation_receipts"
            #expect(try await count("im." + operations, on: sql) == 1)
        }
    }

    @Test("Directory name changes preserve exhausted no-ops and reject required revision increments",
          arguments: ["revision", "visibility_revision"])
    func publicIdentityNameRevisionBoundary(column: String) async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let clock = TestSequenceClock([now])
            let directory = PostgresPublicIdentityDirectory(database: database,
                policy: try .init(maximumQueries: 10, window: 60), now: { clock.now() })
            let original = try #require(try await directory.profile(for: senderID))
            try await sql.raw("UPDATE im.public_user_profiles SET \(unsafeRaw: column) = \(bind: Int64.max) WHERE user_id = \(bind: senderUUID)").run()
            func snapshot() async throws -> [String] {
                var values: [String] = []
                for table in ["public_user_profiles", "public_profile_update_outbox"] {
                    guard let row = try await sql.raw("SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text), '[]'::jsonb)::text AS value FROM im.\(unsafeRaw: table) r").first(decoding: StringValueRow.self) else { throw CancellationError() }
                    values.append(row.value)
                }
                return values
            }
            let before = try await snapshot()
            for _ in 0..<2 {
                await #expect(throws: PublicIdentityDirectoryError.unavailable) {
                    try await directory.updateDisplayName(for: senderID, displayName: "Boundary name")
                }
                #expect(try await snapshot() == before)
                clock.set([Date(timeIntervalSince1970: .nan)])
                #expect(try await directory.updateDisplayName(for: senderID, displayName: original.displayName) == original)
                #expect(try await snapshot() == before)
                clock.set([now])
            }
            try await sql.raw("UPDATE im.public_user_profiles SET \(unsafeRaw: column) = \(bind: Int64.max - 1) WHERE user_id = \(bind: senderUUID)").run()
            let updated = try await directory.updateDisplayName(for: senderID, displayName: "Boundary name")
            #expect(updated.displayName == "Boundary name")
            #expect(try await sql.raw("SELECT \(unsafeRaw: column) AS value FROM im.public_user_profiles WHERE user_id = \(bind: senderUUID)").first(decoding: CountRow.self)?.value == Int64.max)
            #expect(try await count("im.public_profile_update_outbox", on: sql) == 1)
            let committed = try await snapshot()
            for date in [Date(timeIntervalSince1970: .nan), now, Date(timeIntervalSince1970: .infinity)] {
                clock.set([date])
                #expect(try await directory.updateDisplayName(for: senderID, displayName: "Boundary name") == updated)
                #expect(try await snapshot() == committed)
            }
        }
    }

    @Test("Concurrent identical directory name changes return the committed identity once")
    func publicIdentityConcurrentNameUpdate() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let directory = PostgresPublicIdentityDirectory(database: database,
                policy: try .init(maximumQueries: 10, window: 60), now: { now })
            let gate = PostgreSQLTransactionGate()
            let holder = Task {
                try await database.transaction { transaction in
                    let held = try #require(transaction as? any SQLDatabase)
                    try await held.raw("SELECT user_id FROM im.public_user_profiles WHERE user_id = \(bind: senderUUID) FOR UPDATE").run()
                    await gate.holdTransaction()
                }
            }
            await gate.waitUntilHeld()
            let tasks = (0..<2).map { _ in
                Task { try await directory.updateDisplayName(for: senderID, displayName: "Concurrent name") }
            }
            do {
                var blocked = false
                for _ in 0..<500 {
                    let waiting = try await sql.raw("SELECT COUNT(*) AS value FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock' AND query LIKE '%public_user_profiles%'").first(decoding: CountRow.self)?.value ?? 0
                    if waiting == 2 { blocked = true; break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(blocked, "Both real writers must wait on the held profile row")
                await gate.releaseTransaction()
                try await holder.value
                for task in tasks { #expect(try await task.value.displayName == "Concurrent name") }
            } catch {
                for task in tasks { task.cancel() }
                await gate.releaseTransaction()
                _ = await holder.result
                for task in tasks { _ = await task.result }
                throw error
            }
            #expect(try await directory.profile(for: senderID)?.displayName == "Concurrent name")
            #expect(try await count("im.public_profile_update_outbox", on: sql) == 1)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.public_user_profiles WHERE user_id = \(bind: senderUUID) AND revision = 2 AND visibility_revision = 2").first(decoding: CountRow.self)?.value == 1)
        }
    }

    @Test("Directory profile propagation copies the exact persisted update timestamp", arguments: [0, 1, 2, 3, 4, 5, 6])
    func publicIdentityNameTimestampPrecision(clockIndex: Int) async throws {
        let dates: [Double] = [946_684_800 - 0.00000075, 946_684_800 + 0.00000125, 1_750_000_000 + 0.12345725,
                               1_750_000_000 + 0.99999975, -0.00075, -210_866_803_200, 9_224_318_015_990]
        let now = Date(timeIntervalSince1970: dates[clockIndex])
        try await withSeededRoom { database, sql in
            let operation = UUID()
            let directory = PostgresPublicIdentityDirectory(database: database,
                policy: try .init(maximumQueries: 10, window: 60), makeUUID: { operation }, now: { now })
            let updated = try await directory.updateDisplayName(for: senderID, displayName: "Precise name")
            #expect(try await directory.updateDisplayName(for: senderID, displayName: "Precise name") == updated)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.public_profile_update_outbox o JOIN im.public_user_profiles p ON p.user_id = o.source_user_id WHERE o.source_event_id = \(bind: operation) AND o.created_at = p.updated_at AND p.updated_at = \(bind: now) AND o.revision = p.revision").first(decoding: CountRow.self)?.value == 1)
            #expect(try await count("im.public_profile_update_outbox", on: sql) == 1)
        }
    }

    @Test("Profile patches retain unrelated fields and replay the original receipt after later commits")
    func ownProfileImmutableReceipts() async throws {
        try await withSeededRoom { database, sql in
            let store = PostgresProfileUpdateStore(database: database)
            let before = try await store.currentProfile(for: senderID)
            let first = try ProfileUpdateCommand(actorUserID: senderID, operationID: .init(uuid: UUID()), expectedRevision: before.revision,
                patch: .init(displayName: .set("\nCafe\u{301}\t")), firstSubmissionDeadlineMilliseconds: 4_000_000_000_000)
            let a = try await store.update(first)
            let snapshotA = try #require(a.currentSnapshot)
            #expect(snapshotA.publicIdentity?.displayName == "Café")
            let second = try ProfileUpdateCommand(actorUserID: senderID, operationID: .init(uuid: UUID()), expectedRevision: snapshotA.revision,
                patch: .init(displayName: .set("Later")), firstSubmissionDeadlineMilliseconds: 4_000_000_000_000)
            let b = try await store.update(second)
            let replay = try await store.update(first)
            #expect(replay.receipt == a.receipt)
            #expect(replay.currentSnapshot == b.currentSnapshot)
            #expect(replay.currentSnapshot?.revision != snapshotA.revision)
            #expect(try await count("im.public_profile_update_operations", on: sql) == 2)
            #expect(try await count("im.public_profile_update_outbox", on: sql) == 2)
            let recover = ProfileOperationRecoveryRequest(actorUserID: senderID, operationID: first.operationID, fingerprint: first.fingerprint, action: .closeIfAbsent)
            #expect(try await store.recover(recover) == .receipt(a.receipt, currentSnapshot: b.currentSnapshot))
            await #expect(throws: (any Error).self) {
                try await sql.raw("UPDATE im.public_profile_update_operations SET outcome_kind='closed',result_revision=NULL WHERE actor_user_id=\(bind:senderUUID)").run()
            }
        }
    }

    @Test("Profile close and submit serialize, unresolved is not closure", arguments: [false, true])
    func ownProfileCloseAndSubmit(closeFirst: Bool) async throws {
        try await withSeededRoom { database, sql in
            let store = PostgresProfileUpdateStore(database: database)
            let before = try await store.currentProfile(for: senderID)
            let command = try ProfileUpdateCommand(actorUserID: senderID, operationID: .init(uuid:UUID()), expectedRevision: before.revision,
                patch: .init(displayName:.set("New")), firstSubmissionDeadlineMilliseconds:4_000_000_000_000)
            let query = ProfileOperationRecoveryRequest(actorUserID: senderID, operationID: command.operationID, fingerprint: command.fingerprint, action:.query)
            let close = ProfileOperationRecoveryRequest(actorUserID: senderID, operationID: command.operationID, fingerprint: command.fingerprint, action:.closeIfAbsent)
            #expect(try await store.recover(query) == .unresolved)
            if closeFirst { _ = try await store.recover(close) }
            let result = try await store.update(command)
            #expect(result.receipt.outcome == (closeFirst ? .closed : .committed(revision: try #require(ProfileRevision(rawValue:2)), visibilityRevision:try #require(ProfileRevision(rawValue:2)))))
            #expect(try await store.recover(close) == .receipt(result.receipt,currentSnapshot:result.currentSnapshot))
            #expect(try await count("im.public_profile_update_outbox", on:sql) == (closeFirst ? 0 : 1))
            let changed = try ProfileUpdateCommand(actorUserID:senderID,operationID:command.operationID,expectedRevision:before.revision,
                patch:.init(displayName:.set("Other")),firstSubmissionDeadlineMilliseconds:4_000_000_000_000)
            await #expect(throws:ProfileUpdateError.operationPayloadMismatch) { try await store.update(changed) }
            #expect(try await store.recover(.init(actorUserID:senderID,operationID:command.operationID,fingerprint:changed.fingerprint,action:.query)) == .fingerprintConflict)
        }
    }

    @Test("Concurrent profile close and submission have one immutable fact", arguments: 0..<8)
    func ownProfileCloseSubmissionRace(seed:Int) async throws {
        try await withSeededRoom { database, sql in
            let store = PostgresProfileUpdateStore(database:database)
            let before = try await store.currentProfile(for:senderID)
            let command = try ProfileUpdateCommand(actorUserID:senderID,operationID:.init(uuid:UUID()),expectedRevision:before.revision,
                patch:.init(displayName:.set("Race \(seed)")),firstSubmissionDeadlineMilliseconds:4_000_000_000_000)
            let request = ProfileOperationRecoveryRequest(actorUserID:senderID,operationID:command.operationID,fingerprint:command.fingerprint,action:.closeIfAbsent)
            async let update = store.update(command)
            async let close = store.recover(request)
            let result = try await update, recovery = try await close
            #expect(recovery == .receipt(result.receipt,currentSnapshot:result.currentSnapshot))
            #expect(try await count("im.public_profile_update_operations",on:sql) == 1)
            switch result.receipt.outcome {
            case .closed: #expect(try await store.currentProfile(for:senderID) == before)
            case .committed: #expect(try await count("im.public_profile_update_outbox",on:sql) == 1)
            case .rejected: Issue.record("Unexpected rejection in seed \(seed)")
            }
        }
    }

    @Test("Profile rejection is durable and does not become a late mutation", arguments:["revision", "deadline"])
    func ownProfileDurableRejection(reason:String) async throws {
        try await withSeededRoom { database, sql in
            let store = PostgresProfileUpdateStore(database:database)
            let before = try await store.currentProfile(for:senderID)
            let command = try ProfileUpdateCommand(actorUserID:senderID,operationID:.init(uuid:UUID()),
                expectedRevision:reason == "revision" ? try #require(ProfileRevision(rawValue:99)) : before.revision,
                patch:.init(displayName:.set("Rejected")),firstSubmissionDeadlineMilliseconds:reason == "deadline" ? 1 : 4_000_000_000_000)
            let result = try await store.update(command)
            #expect(result.receipt.outcome == .rejected(reason == "deadline" ? .expiredUnsubmitted : .revisionConflict(current:before.revision)))
            #expect(try await store.update(command).receipt == result.receipt)
            #expect(try await store.currentProfile(for:senderID) == before)
            #expect(try await count("im.public_profile_update_outbox",on:sql) == 0)
        }
    }

    @Test("Profile patches handle no-op and exhausted revision counters", arguments:[false,true])
    func ownProfileRevisionBounds(change:Bool) async throws {
        try await withSeededRoom { database, sql in
            try await sql.raw("UPDATE im.public_user_profiles SET revision=\(bind:Int64.max),visibility_revision=\(bind:Int64.max) WHERE user_id=\(bind:senderUUID)").run()
            let store = PostgresProfileUpdateStore(database:database)
            let before = try await store.currentProfile(for:senderID)
            let command = try ProfileUpdateCommand(actorUserID:senderID,operationID:.init(uuid:UUID()),expectedRevision:before.revision,
                patch:.init(displayName:.set(change ? "Changed" : try #require(before.publicIdentity).displayName)),firstSubmissionDeadlineMilliseconds:4_000_000_000_000)
            if change { await #expect(throws:ProfileUpdateError.corruptPersistenceState) { try await store.update(command) } }
            else {
                let result = try await store.update(command)
                #expect(result.currentSnapshot == before)
                #expect(try await store.update(command).receipt == result.receipt)
            }
        }
    }

    @Test("room-log media grants revalidate historical content and provider completion", arguments: ["healthy", "issue-gap", "claim-gap", "provider-gap", "provider-device", "provider-device-expiry", "provider-account", "provider-profile", "provider-reference", "provider-lease", "provider-takeover", "provider-expiry", "avatar-gap", "issue-missing", "claim-missing", "provider-missing"])
    func roomLogMediaAuthorization(scenario: String) async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let clock = LegacyMediaTestClock(now)
            let media = MediaID(uuid: UUID()), device = DeviceID(uuid: UUID()), actor = UserID(uuid: memberTwoUUID)
            let mediaUUID = try #require(media.uuidValue), deviceUUID = try #require(device.uuidValue)
            // Accepted attachments require a verified immutable placement even when
            // this scenario replaces only the signing boundary with a transition fake.
            let root = FileManager.default.temporaryDirectory.appending(path: "room-log-media-\(UUID())", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: root) }
            let resourceFixture = try ConcurrentMediaResourceFixture(root: root, now: { now })
            try await sql.raw("INSERT INTO im.media_objects(media_id,owner_user_id,content_type,byte_count,state,upload_session_id,expires_at,state_updated_at,created_at) VALUES (\(bind: mediaUUID),\(bind: senderUUID),'text/plain',1,'available',\(bind: UUID()),\(bind: now.addingTimeInterval(600)),\(bind: now),\(bind: now))").run()
            try await resourceFixture.seedPlacement(mediaID: mediaUUID, roomID: roomID,
                bytes: Data([0x61]), sql: sql, now: now)
            try await sql.raw("INSERT INTO im.auth_devices(user_id,device_id,created_at,last_active_at) VALUES (\(bind: memberTwoUUID),\(bind: deviceUUID),\(bind: now),\(bind: now))").run()
            let sender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0), capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let message) = try await sender.send(.init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "media baseline", media: [.init(mediaID: media)])) else { throw RoomWriteStoreError.corruptPersistenceState }
            #expect(try await count("im.user_sync_log", on: sql) == 0)
            let store = PostgresMediaStore(database: database)
            let sessions = PostgresMediaDownloadSessionStore(database: database)
            @Sendable func change() async throws {
                if scenario.hasSuffix("gap") {
                    try await sql.raw("UPDATE im.room_memberships SET left_revision=1 WHERE user_id=\(bind: memberTwoUUID)").run()
                    try await sql.raw("UPDATE im.rooms SET membership_revision=1").run()
                    _ = try await mutateAcceptedMessage(database: database, room: roomID, message: message.messageID, operation: "edit", operationID: UUID())
                    try await sql.raw("INSERT INTO im.room_memberships(room_id,user_id,joined_revision) VALUES (\(bind: roomUUID),\(bind: memberTwoUUID),2)").run()
                    try await sql.raw("UPDATE im.rooms SET membership_revision=2").run()
                    if scenario == "avatar-gap" { try await sql.raw("UPDATE im.public_user_profiles SET avatar_media_id=\(bind: mediaUUID) WHERE user_id=\(bind: senderUUID)").run() }
                } else if scenario.hasSuffix("missing") {
                    try await removeAcceptanceForCorruptionTest(database: database, message: try #require(message.messageID.uuidValue))
                } else if scenario == "provider-device-expiry" {
                    try await sql.raw("UPDATE im.auth_devices SET session_expires_at=clock_timestamp()-interval '1 second' WHERE device_id=\(bind: deviceUUID)").run()
                } else if scenario == "provider-device" {
                    try await sql.raw("UPDATE im.auth_devices SET revoked_at=\(bind: now) WHERE device_id=\(bind: deviceUUID)").run()
                } else if scenario == "provider-account" {
                    try await sql.raw("INSERT INTO im.account_disables(user_id,operation_id,reason,operator_principal,disabled_at) VALUES (\(bind: memberTwoUUID),\(bind: UUID()),'policy_enforcement','test',\(bind: now))").run()
                } else if scenario == "provider-profile" {
                    try await sql.raw("UPDATE im.public_user_profiles SET state='suspended' WHERE user_id=\(bind: memberTwoUUID)").run()
                } else if scenario == "provider-reference" {
                    try await sql.raw("UPDATE im.message_media_references SET revoked_at=\(bind: now) WHERE message_id=\(bind: message.messageID.uuidValue!)").run()
                } else if scenario == "provider-lease" || scenario == "provider-takeover" {
                    clock.advance(by: 20)
                } else if scenario == "provider-expiry" { clock.advance(by: 61) }
            }
            if scenario.hasPrefix("issue") || scenario == "avatar-gap" { try await change() }
            if scenario.hasPrefix("issue") || scenario == "avatar-gap" {
                // Avatar presentation has its own lease. A profile reference
                // cannot bypass the attachment's current content audience.
                await #expect(throws: MediaStoreError.downloadNotAuthorized) {
                    _ = try await store.requestDownload(requesterUserID: actor, deviceID: device, mediaID: media, expiresAt: now.addingTimeInterval(60), now: now)
                }
                #expect(try await count("im.media_download_grants", on: sql) == 0)
                return
            }
            let grant = try await store.requestDownload(requesterUserID: actor, deviceID: device, mediaID: media, expiresAt: now.addingTimeInterval(60), now: now)
            if scenario.hasPrefix("claim") {
                try await change()
                await #expect(throws: MediaDownloadSessionStoreError.sessionUnavailable) {
                    _ = try await sessions.claimDownload(requesterUserID: actor, deviceID: device, downloadSessionID: grant.downloadSessionID, now: now, leaseDuration: 15)
                }
                #expect(try await sql.raw("SELECT state AS value FROM im.media_download_grants").first(decoding: StringValueRow.self)?.value == "pending")
                return
            }
            let provider = LegacyMediaTransitionProvider {
                if scenario.hasPrefix("provider") { try await change() }
                if scenario == "provider-takeover" {
                    _ = try await sessions.claimDownload(requesterUserID: actor, deviceID: device, downloadSessionID: grant.downloadSessionID, now: clock.now(), leaseDuration: 15)
                }
            }
            let service = try MediaProviderSessionService(store: sessions, provider: provider, now: { clock.now() })
            if scenario == "healthy" {
                let result = try await service.exchangeDownload(actorUserID: actor, deviceID: device, downloadSessionID: grant.downloadSessionID)
                #expect(result.expiresAt == grant.expiresAt)
            } else if scenario == "provider-expiry" {
                await #expect(throws: MediaProviderSessionError.invalidProviderTarget) {
                    _ = try await service.exchangeDownload(actorUserID: actor, deviceID: device, downloadSessionID: grant.downloadSessionID)
                }
            } else {
                await #expect(throws: MediaDownloadSessionStoreError.sessionUnavailable) {
                    _ = try await service.exchangeDownload(actorUserID: actor, deviceID: device, downloadSessionID: grant.downloadSessionID)
                }
            }
            let expected = scenario == "provider-takeover" ? "claimed" : (scenario == "healthy" ? "consumed" : "pending")
            #expect(try await sql.raw("SELECT state AS value FROM im.media_download_grants").first(decoding: StringValueRow.self)?.value == expected)
            #expect(await provider.calls == 1)
        }
    }

    @Test("message references require accepted and current content audiences", arguments: ["reply-standard", "reply-hybrid", "pin-standard", "pin-hybrid"], ["member", "new-member", "gap-edit", "rejoined", "missing-acceptance", "withdrawn", "accepted-storage-drift", "replay-after-leave", "visible-edit", "hidden-existing-pin", "wrong-completion"])
    func messageReferenceAudience(_ path: String, scenario: String) async throws {
        try await withSeededRoom(path.hasSuffix("hybrid") ? .large : .standard) { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try forwardImportTestProfile()
            let limits = try MessageCommandLimits(maxUTF8Bytes: 64)
            let store = PostgresRoomWriteStore(database: database)
            let authorizedStore = PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: store, shardID: "room-a", epoch: 0)
            let sender = SendMessageService(store: authorizedStore, capacityProfile: profile, limits: limits, now: { now })
            try await sql.raw("UPDATE im.room_memberships SET role='admin' WHERE user_id=\(bind: memberTwoUUID)").run()
            guard case .accepted(let source) = try await sender.send(.init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "reference target")) else { throw RoomWriteStoreError.corruptPersistenceState }
            let target = try #require(source.messageID.uuidValue)
            if scenario == "hidden-existing-pin" {
                try await sql.raw("UPDATE im.room_memberships SET role='owner' WHERE user_id=\(bind: senderUUID)").run()
                let result = try await pinReferenceForTest(database: database, actor: senderID,
                    command: .init(operationID: .init(uuid: UUID()), roomID: roomID, messageID: source.messageID, isPinned: true),
                    expectedRoomSequence: source.roomSequence)
                guard case .receipt(let proof) = result, case .applied = proof.outcome else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            }
            if ["gap-edit", "rejoined"].contains(scenario) {
                try await sql.raw("UPDATE im.room_memberships SET left_revision=1 WHERE user_id=\(bind: memberTwoUUID)").run()
                try await sql.raw("UPDATE im.rooms SET membership_revision=1").run()
                if scenario == "gap-edit" { _ = try await mutateAcceptedMessage(database: database, room: roomID, message: source.messageID, operation: "edit", operationID: UUID()) }
                try await sql.raw("INSERT INTO im.room_memberships(room_id,user_id,role,joined_revision) VALUES (\(bind: roomUUID),\(bind: memberTwoUUID),'admin',2)").run()
                try await sql.raw("UPDATE im.rooms SET membership_revision=2").run()
            } else if ["new-member", "hidden-existing-pin"].contains(scenario) {
                try await sql.raw("UPDATE im.room_memberships SET joined_revision=1 WHERE user_id=\(bind: memberTwoUUID)").run()
                try await sql.raw("UPDATE im.rooms SET membership_revision=1").run()
            } else if scenario == "missing-acceptance" {
                try await removeAcceptanceForCorruptionTest(database: database, message: target)
            } else if scenario == "accepted-storage-drift" {
                try await useMessageRowFixture(database: database, messageID: target, revision: 99)
            } else if scenario == "visible-edit" {
                _ = try await mutateAcceptedMessage(database: database, room: roomID, message: source.messageID, operation: "edit", operationID: UUID())
            } else if scenario == "wrong-completion" {
                // Import-like malformed evidence: preserve its lookup key but
                // bind the immutable result to a different message identity.
                guard ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1" else { throw CancellationError() }
                try await database.transaction { tx in
                    let faultSQL = try #require(tx as? any SQLDatabase)
                    try await faultSQL.raw("ALTER TABLE im.message_send_completions DISABLE TRIGGER USER").run()
                    try await faultSQL.raw("""
                    WITH old AS (DELETE FROM im.message_send_completions WHERE message_id=\(bind: target) RETURNING *)
                    INSERT INTO im.message_send_completions
                    SELECT changed.* FROM old CROSS JOIN LATERAL jsonb_populate_record(NULL::im.message_send_completions, to_jsonb(old)||jsonb_build_object('message_id',\(bind: UUID()))) changed
                    """).run()
                    try await faultSQL.raw("ALTER TABLE im.message_send_completions ENABLE TRIGGER USER").run()
                }
            } else if scenario == "withdrawn" {
                _ = try await mutateAcceptedMessage(database: database, room: roomID, message: source.messageID, operation: "withdraw", operationID: UUID())
            }
            let actor = UserID(uuid: memberTwoUUID), operation = UUID()
            let reply = try SendMessageCommand(roomID: roomID, senderUserID: actor, clientMessageID: .init(uuid: operation), text: "reply", replyTo: .init(messageID: source.messageID), limits: limits)
            let pin = PinnedMessageCommand(operationID: .init(uuid: operation), roomID: roomID, messageID: source.messageID, isPinned: true)
            let pinSequence = UInt64(try #require(try await sql.raw("SELECT room_sequence AS value FROM im.rooms WHERE room_id=\(bind: roomUUID)").first(decoding: CountRow.self)).value)
            var firstPinResult: GroupCapabilityRecoveryResult?
            func run() async throws -> String {
                if path.hasPrefix("reply") {
                    let result = try await authorizedStore.accept(command: reply, capacityProfile: profile, identifiers: try AcceptanceIDFactory().make(at: now), now: now)
                    switch result { case .accepted: return "changed"; case .idempotent: return "replay"; default: return "other" }
                }
                let result = try await pinReferenceForTest(database: database, actor: actor, command: pin, expectedRoomSequence: pinSequence)
                if let original = firstPinResult { #expect(result == original); return "replay" }
                firstPinResult = result
                guard case .receipt(let proof) = result, case .applied = proof.outcome else { return "other" }
                return "changed"
            }
            let allowed = ["member", "rejoined", "accepted-storage-drift", "replay-after-leave", "visible-edit"].contains(scenario)
            let before = try await sql.raw("SELECT jsonb_build_array((SELECT count(*) FROM im.messages),(SELECT count(*) FROM im.room_events),(SELECT count(*) FROM im.room_operation_receipts WHERE domain = 'groupCapability'),(SELECT jsonb_agg(to_jsonb(r)) FROM im.rooms r),(SELECT jsonb_agg(to_jsonb(a)) FROM im.room_admission a))::text AS value").first(decoding: StringValueRow.self)?.value
            do { #expect(try await run() == "changed"); #expect(allowed) }
            catch RoomWriteStoreError.replyTargetNotFound { #expect(!allowed && path.hasPrefix("reply")) }
            catch GroupCapabilitiesStoreError.messageNotFound { #expect(!allowed && path.hasPrefix("pin")) }
            catch GroupCapabilitiesStoreError.messageWithdrawn { #expect(scenario == "withdrawn" && path.hasPrefix("pin")) }
            if !allowed {
                let after = try await sql.raw("SELECT jsonb_build_array((SELECT count(*) FROM im.messages),(SELECT count(*) FROM im.room_events),(SELECT count(*) FROM im.room_operation_receipts WHERE domain = 'groupCapability'),(SELECT jsonb_agg(to_jsonb(r)) FROM im.rooms r),(SELECT jsonb_agg(to_jsonb(a)) FROM im.room_admission a))::text AS value").first(decoding: StringValueRow.self)?.value
                #expect(after == before)
            }
            // This predicate also serves forward export/final acceptance and
            // routed media reads. Its immutable receipt authority must agree.
            let visible = try await sql.raw("SELECT EXISTS(SELECT 1 FROM im.messages message JOIN im.rooms room ON room.room_id=message.room_id WHERE message.message_id=\(bind: target) AND message.withdrawn_at IS NULL AND (\(forwardSourceVisibility(actorID: memberTwoUUID)))) AS value").first(decoding: GroupBoolRowForReferenceTest.self)?.value
            #expect(visible == allowed)
            if scenario == "replay-after-leave" {
                try await sql.raw("UPDATE im.room_memberships SET left_revision=1 WHERE user_id=\(bind: memberTwoUUID)").run()
                try await sql.raw("UPDATE im.rooms SET membership_revision=1").run()
                #expect(try await run() == "replay")
            }
        }
    }

    private struct GroupBoolRowForReferenceTest: Decodable { let value: Bool }

    @Test("room-log edit replacement bridges rejoin without exposing absent revisions")
    func roomLogEditReplacementAfterRejoin() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            try await sql.raw("DELETE FROM im.room_memberships WHERE user_id=\(bind: memberThreeUUID)").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=2").run()
            let sender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0), capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let message) = try await sender.send(.init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "original visible text")) else { throw RoomWriteStoreError.corruptPersistenceState }
            let acceptedEvent = EventID(uuid: try await messageAcceptanceFact(messageID: message.messageID.uuidValue!, roomID: roomUUID, sql: sql).eventID)
            try await sql.raw("UPDATE im.room_memberships SET left_revision=1 WHERE user_id=\(bind: memberTwoUUID)").run()
            try await sql.raw("UPDATE im.rooms SET membership_revision=1").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=1").run()
            let hidden = try await mutateAcceptedMessage(database: database, room: roomID, message: message.messageID, operation: "edit", operationID: UUID(), text: "hidden while absent")
            try await sql.raw("INSERT INTO im.room_memberships (room_id,user_id,joined_revision) VALUES (\(bind: roomUUID),\(bind: memberTwoUUID),2),(\(bind: roomUUID),\(bind: memberThreeUUID),2)").run()
            try await sql.raw("UPDATE im.rooms SET membership_revision=2").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=3").run()
            let visible = try await mutateAcceptedMessage(database: database, room: roomID, message: message.messageID, operation: "edit", operationID: UUID(), expectedRevision: 2, text: "visible after rejoin")
            let payload = try #require(try await sql.raw("SELECT payload::text AS value FROM im.room_events WHERE event_id=\(bind: visible.uuidValue!)").first(decoding: StringValueRow.self)).value
            let body = try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
            let replacement = body["replacement"] as? [String: Any]
            #expect(replacement?["schema_version"] as? Int == 1)
            #expect((replacement?["accepted_event_id"] as? String)?.lowercased() == acceptedEvent.rawValue.lowercased())
            #expect(replacement?["accepted_membership_revision"] as? Int == 0)
            let state = replacement?["state"] as? [String: Any]
            #expect(state?["message_revision"] as? Int == 3 && state?["room_sequence"] as? Int == 1)
            let log = PostgresGroupEventLogStore(database: database)
            let page = try await log.pull(roomID: roomID, actorUserID: .init(uuid: memberTwoUUID), afterRoomSequence: 0, pageSize: 10)
            #expect(page.events.map(\.roomSequence) == [1, 3])
            #expect(!page.events.contains { $0.sourceEventID == hidden })
            let original = try #require(page.events.first)
            let edited = try #require(page.events.last)
            #expect(original.sourceEventID == acceptedEvent && edited.sourceEventID == visible)
            let newcomer = try await log.pull(roomID: roomID, actorUserID: .init(uuid: memberThreeUUID), afterRoomSequence: 0, pageSize: 10)
            #expect(newcomer.events.isEmpty)
            #expect(try await count("im.user_sync_log", on: sql) == 0)
            if let root = ProcessInfo.processInfo.environment["IM_REPLACEMENT_TEST_FIXTURE_DIRECTORY"] {
                let fixture: [String: Any] = ["origin_event_id": acceptedEvent.rawValue, "event_id": visible.rawValue,
                    "accepted": try JSONSerialization.jsonObject(with: original.payload),
                    "edit": try JSONSerialization.jsonObject(with: edited.payload)]
                let directory = URL(fileURLWithPath: root)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: fixture, options: [.sortedKeys, .prettyPrinted])
                    .write(to: directory.appending(path: "room-log.json"), options: .atomic)
            }
        }

    }

    @Test("room pulls intersect original and mutation visibility and advance hidden tails", arguments: ["personal", "roomLog"], ["edit", "withdraw", "reaction"])
    func roomMutationHistoricalRead(_ kind: String, operation: String) async throws {
        let mode: GroupCapacityClass = kind == "personal" ? .standard : .large
        try await withSeededRoom(mode) { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            try await sql.raw("DELETE FROM im.room_memberships WHERE user_id=\(bind: memberThreeUUID)").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=2").run()
            let sender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0), capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let message) = try await sender.send(.init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "original visible text")) else { throw RoomWriteStoreError.corruptPersistenceState }
            let reader = PostgresGroupEventLogStore(database: database)
            // User two misses an edit while absent, then rejoins. User three
            // has never had any accepted-time membership interval.
            try await sql.raw("UPDATE im.room_memberships SET left_revision=1 WHERE user_id=\(bind: memberTwoUUID)").run()
            try await sql.raw("UPDATE im.rooms SET membership_revision=1").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=1").run()
            _ = try await mutateAcceptedMessage(database: database, room: roomID, message: message.messageID, operation: "edit", operationID: UUID())
            try await sql.raw("INSERT INTO im.room_memberships (room_id,user_id,joined_revision) VALUES (\(bind: roomUUID),\(bind: memberTwoUUID),2),(\(bind: roomUUID),\(bind: memberThreeUUID),2)").run()
            try await sql.raw("UPDATE im.rooms SET membership_revision=2").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=3").run()
            let oldMember = UserID(uuid: memberTwoUUID), newMember = UserID(uuid: memberThreeUUID)
            let oldTail = try await reader.pull(roomID: roomID, actorUserID: oldMember, afterRoomSequence: 0, pageSize: 1)
            #expect(oldTail.events.map(\.roomSequence) == [message.roomSequence])
            #expect(oldTail.nextRoomSequence == message.roomSequence && oldTail.hasMore)
            let oldHiddenTail = try await reader.pull(roomID: roomID, actorUserID: oldMember, afterRoomSequence: oldTail.nextRoomSequence, pageSize: 1)
            #expect(oldHiddenTail.events.isEmpty && oldHiddenTail.nextRoomSequence == message.roomSequence + 1 && !oldHiddenTail.hasMore)
            let hiddenTail = try await reader.pull(roomID: roomID, actorUserID: newMember, afterRoomSequence: 0, pageSize: 1)
            #expect(hiddenTail.events.isEmpty && hiddenTail.nextRoomSequence == message.roomSequence && hiddenTail.hasMore)
            let hiddenEnd = try await reader.pull(roomID: roomID, actorUserID: newMember, afterRoomSequence: hiddenTail.nextRoomSequence, pageSize: 1)
            #expect(hiddenEnd.events.isEmpty && hiddenEnd.nextRoomSequence == message.roomSequence + 1 && !hiddenEnd.hasMore)
            let event = try await mutateAcceptedMessage(database: database, room: roomID, message: message.messageID,
                operation: operation, operationID: UUID(), expectedRevision: 2)
            let hiddenMutation = try await reader.pull(roomID: roomID, actorUserID: newMember, afterRoomSequence: hiddenEnd.nextRoomSequence, pageSize: 1)
            #expect(hiddenMutation.events.isEmpty && hiddenMutation.nextRoomSequence == message.roomSequence + 2 && !hiddenMutation.hasMore)
            let first = try await reader.pull(roomID: roomID, actorUserID: oldMember, afterRoomSequence: 0, pageSize: 1)
            #expect(first.events.map(\.roomSequence) == [message.roomSequence] && first.hasMore)
            let originalPayload = try #require(first.events.first?.payload)
            let original = try #require(JSONSerialization.jsonObject(with: originalPayload) as? [String: Any])
            #expect(original["text"] as? String == "original visible text")
            let second = try await reader.pull(roomID: roomID, actorUserID: oldMember, afterRoomSequence: first.nextRoomSequence, pageSize: 1)
            #expect(second.events.isEmpty && second.hasMore)
            #expect(second.nextRoomSequence == message.roomSequence + 1)
            let third = try await reader.pull(roomID: roomID, actorUserID: oldMember, afterRoomSequence: second.nextRoomSequence, pageSize: 1)
            #expect(third.events.map(\.sourceEventID) == [event])
            #expect(third.nextRoomSequence == message.roomSequence + 2 && !third.hasMore)
            // Missing authority cannot turn into silent cursor advancement.
            try await removeAcceptanceForCorruptionTest(database: database, message: try #require(message.messageID.uuidValue))
            await #expect(throws: GroupEventLogError.corruptPersistenceState) {
                try await reader.pull(roomID: roomID, actorUserID: oldMember, afterRoomSequence: message.roomSequence + 1, pageSize: 1)
            }
        }
    }

    @Test("reaction actors need accepted-time visibility before even a no-op", arguments: [GroupCapacityClass.standard, .large], ["newAdd", "newRemove", "rejoined"])
    func reactionRequiresAcceptedMembership(_ mode: GroupCapacityClass, scenario: String) async throws {
        try await withSeededRoom(mode) { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            try await sql.raw("DELETE FROM im.room_memberships WHERE user_id=\(bind: memberThreeUUID)").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=2").run()
            let sender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0), capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let message) = try await sender.send(.init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "original")) else { throw RoomWriteStoreError.corruptPersistenceState }
            try await sql.raw("UPDATE im.room_memberships SET left_revision=1 WHERE user_id=\(bind: memberTwoUUID)").run()
            try await sql.raw("INSERT INTO im.room_memberships (room_id,user_id,joined_revision) VALUES (\(bind: roomUUID),\(bind: memberTwoUUID),2),(\(bind: roomUUID),\(bind: memberThreeUUID),2)").run()
            try await sql.raw("UPDATE im.rooms SET membership_revision=2").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=3").run()
            let actor = UserID(uuid: scenario == "rejoined" ? memberTwoUUID : memberThreeUUID)
            let command = AuthenticatedMessageReaction(roomID: roomID, actorUserID: actor, operationID: .init(uuid: UUID()), messageID: message.messageID, reaction: "👍", action: scenario == "newRemove" ? .remove : .add)
            let frozen = try MessageReactionOperationCommand(command: .init(roomID: command.roomID, actorUserID: command.actorUserID,
                operationID: command.operationID, messageID: command.messageID, reaction: command.reaction, action: command.action),
                expectedReactionRevision: 0, firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
            func change() async throws -> MessageReactionRecoveryResult {
                try await withRoomActivation(database: database, roomID: roomID) { token in
                    try await PostgresMessageReactionOperationStore(database: database, clock: { now })
                        .change(frozen, token: token, capacityProfile: forwardImportTestProfile(), eventID: .init(uuid: UUID()), now: now)
                }
            }
            if scenario == "rejoined" {
                let original = try await change()
                guard case .receipt(let proof) = original, case .committed = proof.outcome else { throw MessageReactionStoreError.corruptPersistenceState }
                try await sql.raw("UPDATE im.room_memberships SET left_revision=3 WHERE user_id=\(bind: memberTwoUUID) AND left_revision IS NULL").run()
                try await sql.raw("UPDATE im.rooms SET membership_revision=3").run()
                #expect(try await change() == original)
            } else {
                let tables = ["rooms", "room_events", "message_reactions", "room_admission", "shard_admission_pools"]
                var before: [String] = []
                for table in tables {
                    before.append(try #require(try await sql.raw("SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text), '[]'::jsonb)::text AS value FROM im.\(ident: table) t").first(decoding: StringValueRow.self)).value)
                }
                guard case .receipt(let rejection) = try await change(), case .rejected(.permissionDenied) = rejection.outcome else {
                    throw MessageReactionStoreError.corruptPersistenceState
                }
                #expect(rejection.validates(identity: try frozen.identity, fingerprint: try frozen.fingerprint))
                #expect(try await count("im.message_reaction_receipts", on: sql) == 1)
                for (index, table) in tables.enumerated() {
                    let after = try #require(try await sql.raw("SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text), '[]'::jsonb)::text AS value FROM im.\(ident: table) t").first(decoding: StringValueRow.self)).value
                    #expect(after == before[index], "Unexpected change to \(table)")
                }
            }
        }
    }

    @Test("message mutations intersect accepted and mutation membership across rejoin", arguments: ["edit", "withdraw", "reaction"])
    func messageMutationHistoricalAudience(_ operation: String) async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            // The third user has no accepted-time interval. User two will
            // leave and rejoin, so visibility must use two independent EXISTS.
            try await sql.raw("DELETE FROM im.room_memberships WHERE user_id=\(bind: memberThreeUUID)").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=2").run()
            let sender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0), capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let message) = try await sender.send(.init(roomID: roomID, actorUserID: senderID,
                clientMessageID: .init(uuid: UUID()), text: "before new member")) else { throw RoomWriteStoreError.corruptPersistenceState }
            try await sql.raw("UPDATE im.room_memberships SET left_revision=1 WHERE user_id=\(bind: memberTwoUUID)").run()
            try await sql.raw("INSERT INTO im.room_memberships (room_id,user_id,joined_revision) VALUES (\(bind: roomUUID),\(bind: memberTwoUUID),2),(\(bind: roomUUID),\(bind: memberThreeUUID),2)").run()
            try await sql.raw("UPDATE im.rooms SET membership_revision=2").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=3").run()
            let event = try await mutateAcceptedMessage(database: database, room: roomID, message: message.messageID, operation: operation, operationID: UUID())
            let log = PostgresGroupEventLogStore(database: database)
            let rejoined = try await log.pull(roomID: roomID, actorUserID: .init(uuid: memberTwoUUID), afterRoomSequence: message.roomSequence, pageSize: 10)
            #expect(rejoined.events.map(\.sourceEventID) == [event])
            let newcomer = try await log.pull(roomID: roomID, actorUserID: .init(uuid: memberThreeUUID), afterRoomSequence: 0, pageSize: 10)
            #expect(newcomer.events.isEmpty)
            #expect(try await count("im.user_sync_log", on: sql) == 0)
        }

    }

    @Test("author can withdraw after original members leave without creating public copies")
    func withdrawAfterAllOriginalMembersLeave() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            try await sql.raw("DELETE FROM im.room_memberships WHERE user_id=\(bind: memberThreeUUID)").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=2").run()
            let sender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0), capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let message) = try await sender.send(.init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "original")) else { throw RoomWriteStoreError.corruptPersistenceState }
            try await sql.raw("UPDATE im.room_memberships SET left_revision=1").run()
            try await sql.raw("INSERT INTO im.room_memberships (room_id,user_id,joined_revision) VALUES (\(bind: roomUUID),\(bind: memberThreeUUID),1)").run()
            try await sql.raw("UPDATE im.rooms SET membership_revision=1").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=1").run()
            // Existing policy permits an author to withdraw after leaving.
            let event = try await mutateAcceptedMessage(database: database, room: roomID, message: message.messageID, operation: "withdraw", operationID: UUID())
            let row = try #require(try await sql.raw("SELECT withdrawn_at IS NOT NULL AS exists FROM im.messages WHERE message_id = \(bind: message.messageID.uuidValue!)").first(decoding: ExistsRow.self))
            #expect(row.exists)
            #expect(try await sql.raw("SELECT count(*) AS value FROM im.room_events WHERE event_id = \(bind: event.uuidValue!)").first(decoding: CountRow.self)?.value == 1)
            let newcomer = try await PostgresGroupEventLogStore(database: database).pull(roomID: roomID, actorUserID: .init(uuid: memberThreeUUID), afterRoomSequence: 0, pageSize: 10)
            #expect(newcomer.events.isEmpty)
            for table in ["user_sync_log"] {
                #expect(try await count("im." + table, on: sql) == 0)
            }
        }

    }

    @Test("message mutations use the original acceptance fact", arguments: ["direct", "directRich", "directReviewed", "standardGroup", "largeGroup"], ["edit", "withdraw", "reaction"])
    func messageMutationAcceptanceFact(_ kind: String, operation: String) async throws {
        let mode: GroupCapacityClass = kind == "largeGroup" ? .large : .standard
        try await withSeededRoom(mode) { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try forwardImportTestProfile()
            let destination: RoomID
            if kind.hasPrefix("direct") {
                let direct = try DirectRoomOperationTestFixture(store: PostgresDirectMessagingStore(database: database, identityReader: PostgresDirectRoomIdentityReader(database: database), projectionDelivery: SuccessfulProjectionDelivery()),
                    capacityProfile: profile, roomShardID: "room-a", now: { now })
                let room = try await direct.openedIdentity(actorUserID: senderID,
                    operationID: .init(uuid: UUID()), targetUserID: .init(uuid: memberTwoUUID), firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
                destination = room.roomID
                // A preceding message must not supply this message’s acceptance identity.
                let precedingStore = PostgresRoomWriteStore(database: database,
                    strangerMessagePolicy: try .init(maximumMessagesPerWindow: 10, window: 86_400), contentReviewMode: .disabled)
                let precedingSender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                    store: precedingStore, shardID: "room-a", epoch: 0), capacityProfile: profile, limits: .init(maxUTF8Bytes: 64), now: { now })
                guard case .accepted = try await precedingSender.send(.init(roomID: destination,
                    actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "preceding message")) else { throw RoomWriteStoreError.corruptPersistenceState }
            } else { destination = roomID }
            let writer = PostgresRoomWriteStore(database: database,
                strangerMessagePolicy: try .init(maximumMessagesPerWindow: 10, window: 86_400), contentReviewMode: kind == "directReviewed" ? .enabled : .disabled)
            let sender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: writer, shardID: "room-a", epoch: 0), capacityProfile: profile, limits: .init(maxUTF8Bytes: 64), now: { now })
            let entities: [MessageEntity] = kind.hasSuffix("Rich") ? [try .init(offsetUTF16: 0, lengthUTF16: 8, kind: .bold)] : []
            guard case .accepted(let message) = try await sender.send(.init(roomID: destination,
                actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "accepted message", entities: entities)) else { throw RoomWriteStoreError.corruptPersistenceState }
            let acceptedEvent = try #require(message.sourceEventID?.uuidValue)
            #expect(try await sql.raw("""
                SELECT EXISTS (
                    SELECT 1 FROM im.message_send_completions
                    WHERE message_id = \(bind: message.messageID.uuidValue!)
                      AND event_id = \(bind: acceptedEvent)
                      AND room_sequence = \(bind: Int64(message.roomSequence))
                ) AS exists
                """).first(decoding: ExistsRow.self)?.exists == true)
            if kind.hasPrefix("direct") {
                let storage = try #require(try await sql.raw("SELECT accepted_event_storage AS value FROM im.messages WHERE message_id=\(bind: message.messageID.uuidValue!)").first(decoding: StringValueRow.self)).value
                #expect(storage == (kind == "directReviewed" ? "room_event" : "message_row"))
            }
            let operationID = UUID()
            let event = try await mutateAcceptedMessage(database: database, room: destination, message: message.messageID, operation: operation, operationID: operationID)
            let page = try await PostgresGroupEventLogStore(database: database).pull(roomID: destination,
                actorUserID: .init(uuid: memberTwoUUID), afterRoomSequence: message.roomSequence - 1, pageSize: 20)
            #expect(page.events.map(\.sourceEventID) == [try #require(message.sourceEventID), event])
            #expect(page.events.map(\.roomSequence) == [message.roomSequence, message.roomSequence + 1])
            let originalPayload = try #require(page.events.first?.payload)
            let original = try #require(JSONSerialization.jsonObject(with: originalPayload) as? [String: Any])
            #expect(original["text"] as? String == "accepted message")
            #expect(!page.hasMore)
            // Completed-operation replay remains available without the send receipt.
            // No production cleanup deletes receipts; deletion here injects loss.
            try await removeAcceptanceForCorruptionTest(database: database, message: try #require(message.messageID.uuidValue))
            let eventsBeforeReplay = try await count("im.room_events", on: sql)
            #expect(try await mutateAcceptedMessage(database: database, room: destination, message: message.messageID,
                operation: operation, operationID: operationID, replay: true) == event)
            #expect(try await count("im.room_events", on: sql) == eventsBeforeReplay)
        }
    }

    @Test("new message mutations cannot guess a missing acceptance fact", arguments: [GroupCapacityClass.standard, .large], ["edit", "withdraw", "reaction"])
    func messageMutationRequiresAcceptance(_ mode: GroupCapacityClass, operation: String) async throws {
        try await withSeededRoom(mode) { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let sender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0),
                capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let message) = try await sender.send(.init(roomID: roomID, actorUserID: senderID,
                clientMessageID: .init(uuid: UUID()), text: "accepted authority")) else { throw RoomWriteStoreError.corruptPersistenceState }
            try await removeAcceptanceForCorruptionTest(database: database, message: try #require(message.messageID.uuidValue))
            let tables = ["rooms", "messages", "room_events", "room_admission", "shard_admission_pools",
                "message_mutation_receipts", "message_reaction_receipts", "message_reactions", "message_projection_state_values"]
            var before: [String] = []
            for table in tables {
                before.append(try #require(try await sql.raw("SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text), '[]'::jsonb)::text AS value FROM im.\(ident: table) t").first(decoding: StringValueRow.self)).value)
            }
            await #expect(throws: MessageAcceptanceFactError.self) {
                try await mutateAcceptedMessage(database: database, room: roomID, message: message.messageID,
                    operation: operation, operationID: UUID())
            }
            for (index, table) in tables.enumerated() {
                let after = try #require(try await sql.raw("SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text), '[]'::jsonb)::text AS value FROM im.\(ident: table) t").first(decoding: StringValueRow.self)).value
                #expect(after == before[index], "Unexpected mutation of \(table)")
            }
        }
    }

    @Test("Argon2id HTTP authentication persists exact inputs and fences concurrent credential replacement")
    func passwordHTTPFullInputAndLegacyIsolation() async throws {
        try await withSeededRoom { database, sql in
            let app = try await Application(.testing)
            let worker = PasswordHashWorker()
            let changing = PasswordCredentialTransitionWorker(worker: worker)
            let store = PostgresPasswordAccountStore(database: database)
            let issuer = try HMACAccountAssertionIssuer(rawKey: Data(repeating: 8, count: 32))
            let limiter = PostgresPasswordLoginAttemptLimiter(database: database,
                policy: try .init(maximumFailures: 10, window: 900, lockout: 900))
            PasswordAccountRoutes(store: store, assertionIssuer: issuer, passwords: changing,
                loginAttemptLimiter: limiter).register(on: app)
            do {
                let password = String(repeating: "x", count: 1023) + "a"
                let device = UUID().uuidString
                try await app.testing { client in
                    let response = try await client.send(.post, to: "api/account-auth/password/register", beforeSend: { request in
                        try request.content.encode(PasswordAccountHTTPRequest(accountHandle: "argon-account", password: password,
                            deviceID: device, publicHandle: "argon_account", displayName: "Argon account"))
                    })
                    #expect(response.status == .ok)
                }
                let initial = try #require(try await store.passwordCredential(for: "argon-account"))
                #expect(PasswordHashPolicy.supports(initial.passwordHash))
                @Sendable func assertion(_ candidate: String, status: HTTPResponse.Status, handle: String = "argon-account") async throws {
                    try await app.testing { client in
                        let response = try await client.send(.post, to: "api/account-auth/password/assertion", beforeSend: { request in
                            try request.content.encode(PasswordAccountHTTPRequest(accountHandle: handle, password: candidate, deviceID: device))
                        })
                        #expect(response.status == status)
                    }
                }
                try await assertion(String(password.dropLast()) + "b", status: .unauthorized)
                try await sql.raw("""
                    CREATE FUNCTION im.password_test_audit_failure() RETURNS trigger AS $$
                    BEGIN
                        IF NEW.outcome = 'assertion_succeeded' THEN RAISE EXCEPTION 'password audit fault'; END IF;
                        RETURN NEW;
                    END;
                    $$ LANGUAGE plpgsql
                    """).run()
                try await sql.raw("CREATE TRIGGER password_test_audit_failure BEFORE INSERT ON im.account_password_authentication_audit FOR EACH ROW EXECUTE FUNCTION im.password_test_audit_failure()").run()
                try await assertion(password, status: .serviceUnavailable)
                #expect(try await count("im.account_password_login_rate_limits", on: sql) == 1)
                #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.account_password_authentication_audit WHERE outcome='assertion_succeeded'").first(decoding: CountRow.self)?.value == 0)
                try await sql.raw("DROP TRIGGER password_test_audit_failure ON im.account_password_authentication_audit").run()
                try await assertion(password, status: .ok)
                #expect(try await count("im.account_password_login_rate_limits", on: sql) == 0)
                let replacementPassword = "independently-reset-password"
                let replacement = try await worker.hash(replacementPassword)
                await changing.arm {
                    try await sql.raw("UPDATE im.account_password_credentials SET password_hash=\(bind: replacement) WHERE account_handle='argon-account'").run()
                }
                // The old password did verify, but the credential changed
                // before successful-authentication audit/assertion publication.
                try await assertion(password, status: .unauthorized)
                #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.account_password_authentication_audit WHERE outcome='assertion_succeeded'").first(decoding: CountRow.self)?.value == 1)
                #expect(try await store.passwordCredential(for: "argon-account")?.passwordHash == replacement)
                #expect(try await !store.completeAuthentication(accountHandle: "argon-account", expected: initial, deviceID: .init(device)))
                try await assertion(replacementPassword, status: .ok)
                // Existing bcrypt remains byte-for-byte intact and restricted;
                // even its matching input must not issue a password assertion.
                let legacy = "$2y$04$oIbUwndVVxRsumcBTvG/guzksLLNSB9GWHMzSydohzjWxRGFVwj3m"
                try await sql.raw("UPDATE im.account_password_credentials SET password_hash=\(bind: legacy) WHERE account_handle='argon-account'").run()
                try await assertion(replacementPassword, status: .unauthorized)
                try await assertion(replacementPassword, status: .unauthorized, handle: "unknown-account")
                #expect(try await store.passwordCredential(for: "argon-account")?.passwordHash == legacy)
                #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.account_password_authentication_audit WHERE outcome='assertion_succeeded'").first(decoding: CountRow.self)?.value == 2)
                await #expect(throws: PasswordAccountStoreError.unavailable) {
                    _ = try await store.register(accountHandle: "legacy-new", passwordHash: legacy,
                        publicHandle: "legacy_new", displayName: "Legacy", deviceID: .init(device))
                }
                #expect(try await count("im.account_password_credentials", on: sql) == 1)
                try await worker.shutdown()
                try await app.shutdown()
            } catch {
                try? await worker.shutdown(); try? await app.shutdown(); throw error
            }
        }
    }

    @Test("Actor forwarding rejects retired activations and recovers a committed pair after response loss",
          arguments: ["source", "target"], [false, true])
    func foregroundForwardOwnerStageChange(_ changed: String, afterAcceptance: Bool) async throws {
        try await withForwardOwnerDatabases(mode: .standard) { control, owner, _, sql, sourceRoom in
            let now = Date(), profile = try forwardImportTestProfile()
            let limits = try MessageCommandLimits(maxUTF8Bytes: 64)
            try await sql.raw("UPDATE im.shard_admission_pools SET valid_until=clock_timestamp()+interval '10 minutes'").run()
            let write = PostgresRoomWriteStore(database: owner)
            let sender = SendMessageService(store: PolicyAuthorizedTestWriteStore(database: owner,
                controlDatabase: control, store: write, shardID: "room-b", epoch: 0),
                capacityProfile: profile, limits: limits, now: { now })
            guard case .accepted(let source) = try await sender.send(.init(roomID: sourceRoom,
                actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "stage change")) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            let direct = DirectRoomOperationTestFixture(store: PostgresDirectMessagingStore(database: owner,
                identityReader: PostgresDirectRoomIdentityReader(database: control),
                projectionDelivery: SuccessfulProjectionDelivery()), capacityProfile: profile,
                roomShardID: "room-b", now: { now })
            let actor = UserID(uuid: memberTwoUUID)
            let target = try await direct.openedIdentity(actorUserID: actor, operationID: .init(uuid: UUID()),
                targetUserID: senderID, firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
            let changing = changed == "source" ? sourceRoom : target.roomID
            let pair = ActorForwardPairWire(actorUserID: actor, operationID: .init(uuid: UUID()),
                source: try .init(roomID: sourceRoom, messageID: source.messageID, revision: .init(1)),
                targetRoomID: target.roomID)
            try await withFixturePolicyOwners(database: control,
                projectionDelivery: SuccessfulProjectionDelivery()) { owners in
                @Sendable func execute(_ tokens: [RoomActivationToken]) async throws -> ActorForwardMessageResultWire {
                    let policies = RoomPolicyAuthorizationService(roomDatabase: owner, policyOwners: owners,
                        endpoint: "forward-stage-test", maximumRooms: 2)
                    do {
                        let executor = ActorForwardPairDomainExecutor(database: owner,
                            write: write.usingControlDatabase(control), capacityProfile: profile, limits: limits,
                            now: { now }).usingPolicyAuthorizations(policies)
                        let result = try await executor.execute(pair, activationTokens: tokens)
                        await policies.shutdown()
                        return result
                    } catch {
                        await policies.shutdown()
                        throw error
                    }
                }
                let prior = try await withRoomActivations(database: owner,
                    roomIDs: [sourceRoom, target.roomID], shardID: "room-b") { originalTokens in
                    var committed: ActorForwardMessageResultWire?
                    if afterAcceptance {
                        // Commit the real message and pair result, then discard the response as a lost ACK.
                        committed = try await execute(originalTokens)
                        #expect(committed?.errorCode == nil && committed?.messageID != nil)
                    }
                    try await sql.raw("UPDATE im.rooms SET owner_epoch=1 WHERE room_id=\(bind: changing.uuidValue!)").run()
                    try await sql.raw("UPDATE im.rooms SET owner_epoch=1 WHERE room_id=\(bind: changing.uuidValue!)").run()
                    await #expect(throws: RoomActorStateError.ownerChanged) {
                        _ = try await execute(originalTokens)
                    }
                    #expect(try await count("im.messages", on: sql) == (afterAcceptance ? 2 : 1))
                    #expect(try await count("im.message_forward_operations", on: sql) == (afterAcceptance ? 1 : 0))
                    #expect(try await count("im.message_forward_operations WHERE result_message_id IS NOT NULL", on: sql)
                        == (afterAcceptance ? 1 : 0))
                    return (committed, originalTokens)
                }
                let committed = prior.0, originalTokens = prior.1
                let replacementOwners: [RoomID: RoomDataOwner] = [
                    sourceRoom: try .init(shardID: "room-b", epoch: changed == "source" ? 1 : 0),
                    target.roomID: try .init(shardID: "room-b", epoch: changed == "target" ? 1 : 0)
                ]
                try await withRoomActivations(database: owner, owners: replacementOwners) { replacementTokens in
                    let accepted = try await execute(replacementTokens)
                    #expect(accepted.errorCode == nil && accepted.messageID != nil)
                    if let committed { #expect(accepted == committed) }
                    let stableClient = try #require(try await sql.raw("SELECT target_client_message_id::text AS value FROM im.message_forward_operations")
                        .first(decoding: StringValueRow.self)).value
                    let repeats = try await withThrowingTaskGroup(of: ActorForwardMessageResultWire.self) { group in
                        for _ in 0..<8 { group.addTask { try await execute(replacementTokens) } }
                        var results: [ActorForwardMessageResultWire] = []
                        for try await result in group { results.append(result) }
                        return results
                    }
                    #expect(repeats.count == 8 && repeats.allSatisfy { $0 == accepted })
                    #expect(try await count("im.messages", on: sql) == 2)
                    #expect(try await count("im.message_send_completions", on: sql) == 2)
                    #expect(try await count("im.message_forward_operations", on: sql) == 1)
                    #expect(try await sql.raw("SELECT target_client_message_id::text AS value FROM im.message_forward_operations")
                        .first(decoding: StringValueRow.self)?.value == stableClient)
                    #expect(try await count("im.message_forward_operations WHERE result_message_id IS NOT NULL", on: sql) == 1)
                    // Success recovery retains the original pair after later source edits.
                    try await sql.raw("UPDATE im.messages SET content_revision=2 WHERE message_id=\(bind: source.messageID.uuidValue!)").run()
                    #expect(try await execute(replacementTokens) == accepted)
                    await #expect(throws: RoomActorStateError.ownerChanged) {
                        _ = try await execute(originalTokens)
                    }
                    try await assertAllAcceptedMessagesHaveCompletions(sql: sql)
                }
            }
        }
    }

    @Test("colocated foreground forwards preserve source and target owner epochs", arguments: ["source", "target"])
    func foregroundForwardOwnerFence(_ changed: String) async throws {
        try await withForwardOwnerDatabases(mode: .standard) { control, owner, sql, ownerSQL, sourceRoom in
            let now = Date()
            let profile = try forwardImportTestProfile(), limits = try MessageCommandLimits(maxUTF8Bytes: 64)
            try await ownerSQL.raw("UPDATE im.shard_admission_pools SET valid_until=clock_timestamp()+interval '10 minutes'").run()
            let write = PostgresRoomWriteStore(database: owner)
            let send = SendMessageService(store: PolicyAuthorizedTestWriteStore(database: owner,
                controlDatabase: control, store: write, shardID: "room-b", epoch: 0), capacityProfile: profile, limits: limits, now: { now })
            guard case .accepted(let source) = try await send.send(.init(roomID: sourceRoom, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "foreground owner")) else { throw RoomWriteStoreError.corruptPersistenceState }
            let direct = try DirectRoomOperationTestFixture(store: PostgresDirectMessagingStore(database: owner, identityReader: PostgresDirectRoomIdentityReader(database: control), projectionDelivery: SuccessfulProjectionDelivery()), capacityProfile: profile, roomShardID: "room-b", now: { now })
            let target = try await direct.openedIdentity(actorUserID: .init(uuid: memberTwoUUID), operationID: .init(uuid: UUID()), targetUserID: senderID, firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
            let changingRoom = changed == "source" ? sourceRoom : target.roomID
            try await withFixturePolicyOwners(database: control,
                projectionDelivery: SuccessfulProjectionDelivery()) { owners in
            func routed(database: any Database) async throws -> ActorForwardingCoordinator {
                let directory = FrozenTestRoomRoutes(values: try await PostgresRoomShardRouter(database: owner).existingRoutes(for: [sourceRoom, target.roomID]))
                let executor = ActorForwardPairDomainExecutor(database: database,
                    write: PostgresRoomWriteStore(database: database).usingControlDatabase(control), capacityProfile: profile,
                    limits: limits, now: { now })
                let cross = try ActorCrossOwnerForwardService(shardID: "room-b", receipts: PostgresForwardReceiptStore(database: database),
                        jobs: PostgresForwardDeliveryStore(database: database),
                    sourceCommand: forwardSourceCommandUnexpected, deadline: { .now + .seconds(30) })
                return try .init(shardID: "room-b", directory: directory,
                    pair: .init { pair, deadline in
                        let rooms = [pair.source.roomID, pair.targetRoomID].sorted { $0.rawValue < $1.rawValue }
                        let first = try await directory.route(for: rooms[0])
                        let second = try await directory.route(for: rooms[1])
                        return try await withRoomActivation(database: database, roomID: rooms[0],
                            shardID: first.shardID, epoch: first.epoch) { firstToken in
                            try await withRoomActivation(database: database, roomID: rooms[1],
                                shardID: second.shardID, epoch: second.epoch) { secondToken in
                                let policies = RoomPolicyAuthorizationService(roomDatabase: database,
                                    policyOwners: owners, endpoint: "routed-forward-fence-test", maximumRooms: 2)
                                do {
                                    let result = try await executor.usingPolicyAuthorizations(policies)
                                        .execute(pair, activationTokens: [firstToken, secondToken], deadline: deadline)
                                    await policies.shutdown()
                                    return result
                                } catch {
                                    await policies.shutdown()
                                    throw error
                                }
                            }
                        }
                    }, crossOwner: cross, deadline: { .now + .seconds(30) })
            }
            func command() throws -> ForwardMessagesCommand {
                try .init(operationID: .init(uuid: UUID()), sources: [.init(roomID: sourceRoom, messageID: source.messageID, revision: .init(1))], targetRoomIDs: [target.roomID])
            }
            let original = try command()
            let stale = try await routed(database: owner)
            try await ownerSQL.raw("UPDATE im.rooms SET owner_epoch=1 WHERE room_id=\(bind: changingRoom.uuidValue!)").run()
            await #expect(throws: RoomActorStateError.ownerChanged) { _ = try await stale.forward(actorUserID: .init(uuid: memberTwoUUID), command: original) }
            #expect(try await count("im.messages", on: ownerSQL) == 1)
            #expect(try await count("im.message_forward_operations", on: ownerSQL) == 0)
            let cached = try await routed(database: owner)
            let accepted = try await cached.forward(actorUserID: .init(uuid: memberTwoUUID), command: original)
            #expect(accepted.count == 1 && accepted[0].errorCode == nil)
            try await ownerSQL.raw("UPDATE im.rooms SET owner_epoch=2 WHERE room_id=\(bind: changingRoom.uuidValue!)").run()
            for input in [original, try command()] {
                await #expect(throws: RoomActorStateError.ownerChanged) { _ = try await cached.forward(actorUserID: .init(uuid: memberTwoUUID), command: input) }
            }
            let current = try await routed(database: owner)
            #expect(try await current.forward(actorUserID: .init(uuid: memberTwoUUID), command: original) == accepted)
            #expect(try await count("im.messages", on: ownerSQL) == 2)
            #expect(try await count("im.message_forward_operations", on: ownerSQL) == 1)
            #expect(try await count("im.message_forward_operations", on: sql) == 0)
            try await ownerSQL.raw("UPDATE im.rooms SET room_shard_id='retired' WHERE room_id=\(bind: changingRoom.uuidValue!)").run()
            await #expect(throws: RoomActorStateError.ownerChanged) { _ = try await current.forward(actorUserID: .init(uuid: memberTwoUUID), command: original) }
            try await ownerSQL.raw("UPDATE im.rooms SET room_shard_id='room-b' WHERE room_id=\(bind: changingRoom.uuidValue!)").run()
            let wrong = try await routed(database: control)
            await #expect(throws: RoomActorStateError.roomNotFound) {
                _ = try await wrong.forward(actorUserID: .init(uuid: memberTwoUUID), command: original)
            }
            let barrier = InviteImportTestBarrier()
            let holder = Task {
                try await owner.transaction { transaction in
                    let locked = try #require(transaction as? any SQLDatabase)
                    try await locked.raw("SELECT room_id FROM im.rooms WHERE room_id=\(bind: changingRoom.uuidValue!) FOR NO KEY UPDATE").run()
                    await barrier.hold()
                    try await locked.raw("UPDATE im.rooms SET owner_epoch=3 WHERE room_id=\(bind: changingRoom.uuidValue!)").run()
                }
            }
            await barrier.waitUntilHeld()
            let queued = Task { try await routed(database: owner).forward(actorUserID: .init(uuid: memberTwoUUID), command: original) }
            do {
                var waiting = false
                for _ in 0..<1000 {
                    waiting = try await ownerSQL.raw("SELECT COUNT(*) AS value FROM pg_stat_activity WHERE datname=current_database() AND wait_event_type='Lock' AND query LIKE '%owner_epoch%' AND query LIKE '%FOR NO KEY UPDATE%'").first(decoding: CountRow.self)?.value == 1
                    if waiting { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(waiting)
                await barrier.release(); try await holder.value
                await #expect(throws: RoomActorStateError.ownerChanged) { _ = try await queued.value }
            } catch {
                await barrier.release(); _ = try? await holder.value; _ = try? await queued.value
                throw error
            }
            #expect(try await count("im.messages", on: ownerSQL) == 2)
            #expect(try await count("im.message_forward_operations", on: ownerSQL) == 1)
            try await assertAllAcceptedMessagesHaveCompletions(sql: ownerSQL)
            }
        }
    }

    @Test("forward inbox receiving waits for the target owner before creating durable work")
    func forwardInboxReceiveOwnerFenceWait() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { sourceDB, targetDB, _, targetSQL, target in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try forwardImportTestProfile()
            let send = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: sourceDB, controlDatabase: sourceDB,
                store: PostgresRoomWriteStore(database: sourceDB), shardID: "room-a", epoch: 0), capacityProfile: profile, limits: .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let source) = try await send.send(.init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "receive epoch")) else { throw ForwardInboxError.corruptPersistenceState }
            let export = try await PostgresForwardExportStore(database: sourceDB).prepare(actorUserID: .init(uuid: memberTwoUUID), operationID: .init(uuid: UUID()), source: .init(roomID: roomID, messageID: source.messageID, revision: .init(1)), sourceRoute: .init(shardID: "room-a", epoch: 0), targetRoomID: target, targetRoute: .init(shardID: "room-b", epoch: 0), now: now)
            let inbox = PostgresForwardInboxStore(database: targetDB)
            let barrier = InviteImportTestBarrier()
            let holder = Task {
                try await targetDB.transaction { transaction in
                    let sql = try #require(transaction as? any SQLDatabase)
                    try await sql.raw("SELECT room_id FROM im.rooms WHERE room_id=\(bind: target.uuidValue!) FOR NO KEY UPDATE").run()
                    await barrier.hold()
                    try await sql.raw("UPDATE im.rooms SET owner_epoch=1 WHERE room_id=\(bind: target.uuidValue!)").run()
                }
            }
            await barrier.waitUntilHeld()
            let receive = Task { try await inbox.receive(export, now: now) }
            do {
                var waiting = false
                for _ in 0..<1000 {
                    waiting = try await targetSQL.raw("SELECT COUNT(*) AS value FROM pg_stat_activity WHERE datname=current_database() AND wait_event_type='Lock' AND query LIKE '%owner_epoch%' AND query LIKE '%FOR SHARE%'").first(decoding: CountRow.self)?.value == 1
                    if waiting { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(waiting)
                await barrier.release(); try await holder.value
                await #expect(throws: ForwardInboxError.ownerChanged) { try await receive.value }
            } catch {
                await barrier.release(); _ = try? await holder.value; _ = try? await receive.value
                throw error
            }
            #expect(try await count("im.message_forward_inbox", on: targetSQL) == 0)
            #expect(try await count("im.messages", on: targetSQL) == 0)
        }
    }

    @Test("shared receipt batches isolate owner errors and keep scalar replay consistent", arguments: [GroupCapacityClass.standard, .large])
    func readReceiptOwnerMixedBatch(_ mode: GroupCapacityClass) async throws {
        try await withForwardOwnerDatabases(mode: mode) { control, owner, sql, ownerSQL, room in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let service = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: owner, controlDatabase: control,
                store: PostgresRoomWriteStore(database: owner), shardID: "room-b", epoch: 0), capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { now })
            var lastMessageID: MessageID?
            for _ in 0..<2 {
                guard case .accepted(let message) = try await service.send(.init(roomID: room, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "receipt owner")) else { throw ReadReceiptStoreError.corruptPersistenceState }
                lastMessageID = message.messageID
            }
            let messageID = try #require(lastMessageID)
            try await ownerSQL.raw("DELETE FROM im.public_user_profiles").run()
            try await ownerSQL.raw("UPDATE im.rooms SET owner_epoch=2 WHERE room_id=\(bind: room.uuidValue!)").run()
            let ownerStore = PostgresReadReceiptStore(database: owner)
            let expiredRoom = RoomID(uuid: UUID()), wrongShardRoom = RoomID(uuid: UUID())
            let missingRoom = RoomID(uuid: UUID())
            // A batch has one activation token per room. Use separate rooms for
            // stale-owner and wrong-shard rows so valid siblings retain their token.
            for (copy, shard) in [(expiredRoom, "room-b"), (wrongShardRoom, "wrong")] {
                try await ownerSQL.raw("""
                    INSERT INTO im.rooms(room_id,room_kind,room_shard_id,owner_epoch,capacity_profile_id,capacity_class,room_sequence)
                    SELECT \(bind: copy.uuidValue!),room_kind,\(bind: shard),owner_epoch,capacity_profile_id,capacity_class,room_sequence
                    FROM im.rooms WHERE room_id=\(bind: room.uuidValue!)
                    """).run()
            }
            @Sendable func request(_ user: UserID, _ sequence: UInt64, roomID: RoomID? = nil) throws -> ReadReceiptRecordRequest {
                .init(command: try .init(roomID: roomID ?? room, actorUserID: user, operationID: .init(uuid: UUID()), readThroughRoomSequence: sequence), now: now)
            }
            let first = try request(.init(uuid: memberTwoUUID), 1)
            let expired = try request(.init(uuid: memberTwoUUID), 2, roomID: expiredRoom)
            let wrongShard = try request(.init(uuid: memberThreeUUID), 2, roomID: wrongShardRoom)
            let missing = try request(.init(uuid: memberThreeUUID), 1, roomID: missingRoom)
            let overSequence = try request(.init(uuid: memberThreeUUID), 3)
            let outsider = try request(.init(uuid: UUID()), 1)
            let second = try request(.init(uuid: memberThreeUUID), 2)
            let results = try await withRoomActivation(database: owner, roomID: room, shardID: "room-b", epoch: 2) { token in
                let expiredToken = RoomActivationToken(roomID: expiredRoom,
                    owner: try .init(shardID: "room-b", epoch: 1), activationEpoch: token.activationEpoch, host: token.host)
                let wrongShardToken = RoomActivationToken(roomID: wrongShardRoom,
                    owner: token.owner, activationEpoch: token.activationEpoch, host: token.host)
                let missingToken = RoomActivationToken(roomID: missingRoom,
                    owner: token.owner, activationEpoch: token.activationEpoch, host: token.host)
                return try await ownerStore.recordBatchActivationValidated(
                    [first, expired, wrongShard, missing, overSequence, outsider, second],
                    scope: .init(tokens: [token, expiredToken, wrongShardToken, missingToken]))
            }
            #expect(results.count == 7)
            guard case .success(.recorded(let firstValue)) = results[0], case .success(.recorded(let secondValue)) = results[6] else { throw ReadReceiptStoreError.corruptPersistenceState }
            #expect(firstValue.readThroughRoomSequence == 1 && secondValue.readThroughRoomSequence == 2)
            #expect(Array(results[1...3]) == [.failure(.ownerChanged), .failure(.ownerChanged), .failure(.ownerChanged)])
            #expect(results[4] == .failure(.roomSequenceNotFound) && results[5] == .failure(.actorNotMember))
            #expect(try await ownerSQL.raw("SELECT COUNT(*) AS value FROM im.read_receipt_operations").first(decoding: CountRow.self)?.value == 2)
            try await withRoomActivation(database: owner, roomID: room, shardID: "room-b", epoch: 2) { token in
                let stale = RoomActivationToken(roomID: room, owner: try .init(shardID: "room-b", epoch: 1),
                    activationEpoch: token.activationEpoch, host: token.host)
                await #expect(throws: ReadReceiptStoreError.ownerChanged) {
                    _ = try await ownerStore.recordActivationValidated(command: first.command, token: stale, now: now)
                }
                let conflicting = try RecordReadReceiptCommand(roomID: room, actorUserID: first.command.actorUserID, operationID: first.command.operationID, readThroughRoomSequence: 2)
                #expect(try await ownerStore.recordActivationValidated(command: conflicting, token: token, now: now) == .idempotencyConflict)
            }
            // Production records receipts in one room-actor activation turn and
            // filters owner reader candidates with current control privacy.
            let controlStore = PostgresReadReceiptStore(database: control)
            try await withRoomActivation(database: owner, roomID: room, shardID: "room-b", epoch: 2) { token in
                let replayed = try await ownerStore.recordBatchActivationValidated([first, second], scope: try .init(tokens: [token]))
                guard case .success(.idempotent) = replayed[0], case .success(.idempotent) = replayed[1] else { throw ReadReceiptStoreError.corruptPersistenceState }
                let raced = try request(.init(uuid: memberTwoUUID), 2)
                let races = try await withThrowingTaskGroup(of: ReadReceiptOutcome.self) { tasks in
                    for i in 0..<20 {
                        tasks.addTask {
                            if i.isMultiple(of: 2) { return try await ownerStore.recordActivationValidated(command: raced.command, token: token, now: now) }
                            let values = try await ownerStore.recordBatchActivationValidated([raced], scope: try .init(tokens: [token]))
                            switch try #require(values.first) { case .success(let value): return value; case .failure(let error): throw error }
                        }
                    }
                    var values: [ReadReceiptOutcome] = []
                    for try await value in tasks { values.append(value) }
                    return values
                }
                #expect(races.filter { if case .recorded = $0 { true } else { false } }.count == 1)
                #expect(races.filter { if case .idempotent = $0 { true } else { false } }.count == 19)
                @Sendable func visibleReaders() async throws -> [UserID] {
                    let page = try await ownerStore.readerCandidates(roomID: room, messageID: messageID, actorUserID: senderID, cursor: nil, pageSize: 10)
                    let candidates = page.candidates.map(\.userID)
                    let identities = try await controlStore.visibleReaderIdentities(actorUserID: senderID, candidateUserIDs: candidates)
                    return candidates.filter { identities[$0] != nil }
                }
                #expect(Set(try await visibleReaders()) == [UserID(uuid: memberTwoUUID), UserID(uuid: memberThreeUUID)])
                try await sql.raw("INSERT INTO im.user_read_receipt_preferences(user_id, allows_group_read_receipts, updated_at) VALUES (\(bind: memberThreeUUID), false, \(bind: now)) ON CONFLICT(user_id) DO UPDATE SET allows_group_read_receipts=false").run()
                #expect(try await visibleReaders() == [UserID(uuid: memberTwoUUID)])
            }
            #expect(try await ownerSQL.raw("SELECT COUNT(*) AS value FROM im.read_receipt_operations").first(decoding: CountRow.self)?.value == 3)
            #expect(try await ownerSQL.raw("SELECT COUNT(*) AS value FROM im.public_user_profiles").first(decoding: CountRow.self)?.value == 0)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.read_receipt_operations").first(decoding: CountRow.self)?.value == 0)
            print("PASS shared receipt owner batch \(mode): per-row epoch/shard/missing/domain errors; scalar/batch twenty retries commit once; control privacy retained")
        }
    }

    @Test("moderation fences the selected owner before business and audit replay", arguments: [GroupCapacityClass.standard, .large], ["redact", "mute", "remove", "safety_redact", "freeze", "unfreeze"])
    func routedModerationOwnerEpochFence(_ mode: GroupCapacityClass, _ kind: String) async throws {
        try await withForwardOwnerDatabases(mode: mode) { control, owner, sql, ownerSQL, room in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            try await ownerSQL.raw("UPDATE im.room_memberships SET role='owner' WHERE user_id=\(bind: senderUUID)").run()
            try await ownerSQL.raw("UPDATE im.rooms SET membership_revision=1, group_permission_revision=1 WHERE room_id=\(bind: room.uuidValue!)").run()
            let profile = try forwardImportTestProfile()
            let send = SendMessageService(store: PolicyAuthorizedTestWriteStore(database: owner, controlDatabase: control,
                store: PostgresRoomWriteStore(database: owner), shardID: "room-b", epoch: 0), capacityProfile: profile,
                limits: try .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let message) = try await send.send(.init(roomID: room, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "original")) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            try await ownerSQL.raw("DELETE FROM im.public_user_profiles").run()
            let router = PostgresRoomShardRouter(database: control)
            let operation = UUID()
            let safetyActor = UserID(uuid: UUID())
            if kind == "unfreeze" { try await ownerSQL.raw("UPDATE im.rooms SET frozen_at=\(bind: now), frozen_by_user_id=\(bind: safetyActor.uuidValue!) WHERE room_id=\(bind: room.uuidValue!)").run() }
            let frozenMessageCommand: MessageModerationCommand?
            if kind == "redact" {
                frozenMessageCommand = try await freezeMessageModerationFixture(database: owner, roomID: room,
                    actorUserID: senderID, operationID: .init(uuid: operation), messageID: message.messageID,
                    reasonCode: .init("abuse_spam"), now: now, ownerRoute: .init(shardID: "room-b", epoch: 0))
            } else { frozenMessageCommand = nil }
            @Sendable func run(_ route: any RoomShardRouting, on database: any Database, operationID: UUID, colocated: Bool = false, local: Bool = false) async throws -> String {
                let ownerStore = PostgresModerationStore(database: database)
                let action: ModerationAction = switch kind {
                case "mute": .muteMember; case "remove": .removeMember; case "freeze": .freezeRoom; case "unfreeze": .unfreezeRoom; default: .redactMessage
                }
                let result: ModerationOutcome
                if kind == "safety_redact" || kind == "freeze" || kind == "unfreeze" {
                    if local {
                        let service = TrustedSafetyModerationService(store: ownerStore, safetyActorUserID: safetyActor, capacityProfile: profile, now: { now })
                        result = try await service.apply(TrustedSafetyModeration(roomID: room, operationID: .init(uuid: operationID), action: action,
                            messageID: action == .redactMessage ? message.messageID : nil, expectedMessageRevision: action == .redactMessage ? 1 : nil,
                            reasonCode: .init("abuse_spam")))
                    } else {
                        let selected = try await route.route(for: room)
                        guard selected.shardID == "room-b" || (colocated && selected.shardID == "colocated") else { throw RoomShardStorageRegistryError.unknownShardID }
                        let command = try ModerationCommand(roomID: room, actorUserID: safetyActor, operationID: .init(uuid: operationID), action: action,
                            messageID: action == .redactMessage ? message.messageID : nil, expectedMessageRevision: action == .redactMessage ? 1 : nil,
                            reasonCode: .init("abuse_spam"))
                        guard let ownerSQL = database as? any SQLDatabase else { throw ModerationStoreError.corruptPersistenceState }
                        try await requireRoomOwner(roomID: room.uuidValue!, route: selected, sql: ownerSQL)
                        result = try await withRoomActivation(database: database, roomID: room,
                            shardID: selected.shardID, epoch: Int64(selected.epoch)) { token in
                            try await PostgresModerationStore(database: database,
                                activationScope: .init(tokens: [token])).applyTrustedSafety(command: command,
                                    capacityProfile: profile, eventID: .init(uuid: UUID()), now: now)
                        }
                    }
                } else if kind == "mute" || kind == "remove" {
                    let resolved=try await route.route(for:room)
                    guard resolved.shardID == "room-b" || (colocated && resolved.shardID == "colocated") else { throw RoomShardStorageRegistryError.unknownShardID }
                    result=try await applyAdmittedMemberFixture(database:database,command:.init(roomID:room,actorUserID:senderID,operationID:.init(uuid:operationID),action:action,targetUserID:.init(uuid:memberTwoUUID),muteUntil:kind == "mute" ? now.addingTimeInterval(300):nil,reasonCode:.init("abuse_spam")),profile:profile,eventID:.init(uuid:UUID()),now:now,ownerRoute:resolved)
                } else {
                    let resolved = try await route.route(for: room)
                    guard resolved.shardID == "room-b" || (colocated && resolved.shardID == "colocated") else { throw RoomShardStorageRegistryError.unknownShardID }
                    let original = try #require(frozenMessageCommand)
                    let frozen: MessageModerationCommand
                    if operationID == operation { frozen = original }
                    else {
                        frozen = try await freezeMessageModerationFixture(database: database, roomID: room,
                            actorUserID: senderID, operationID: .init(uuid: operationID), messageID: message.messageID,
                            reasonCode: .init("abuse_spam"), now: now, ownerRoute: resolved)
                    }
                    let response = try await submitMessageModerationFixture(database: database, command: frozen,
                        profile: profile, eventID: .init(uuid: UUID()), now: now, ownerRoute: resolved)
                    guard case .receipt(let proof) = response, proof.validates(intent: frozen.intent), case .redacted = proof.outcome else { throw CancellationError() }
                    return "receipt"
                }
                switch result { case .applied: return "changed"; case .idempotent: return "replay"; default: return "other" }
            }
            let table = kind == "redact" || kind == "mute" || kind == "remove" ? "room_operation_receipts" : "moderation_operations"
            let before = try await ownerSQL.raw("SELECT to_jsonb(x)::text AS value FROM im.rooms x WHERE room_id=\(bind: room.uuidValue!)").first(decoding: StringValueRow.self)?.value
            let sequenceBefore = try await ownerSQL.raw("SELECT room_sequence AS value FROM im.rooms WHERE room_id=\(bind: room.uuidValue!)").first(decoding: CountRow.self)?.value
            await #expect(throws: RoomOwnerFenceError.ownerChanged) { _ = try await run(router, on: owner, operationID: operation) }
            #expect(try await ownerSQL.raw("SELECT COUNT(*) AS value FROM im.\(unsafeRaw: table)").first(decoding: CountRow.self)?.value == 0)
            #expect(try await ownerSQL.raw("SELECT to_jsonb(x)::text AS value FROM im.rooms x WHERE room_id=\(bind: room.uuidValue!)").first(decoding: StringValueRow.self)?.value == before)
            #expect(try await ownerSQL.raw("SELECT room_sequence AS value FROM im.rooms WHERE room_id=\(bind: room.uuidValue!)").first(decoding: CountRow.self)?.value == sequenceBefore)
            #expect(try await ownerSQL.raw("SELECT COUNT(*) AS value FROM im.moderation_audit_entries").first(decoding: CountRow.self)?.value == 0)
            try await sql.raw("UPDATE im.rooms SET owner_epoch=0 WHERE room_id=\(bind: room.uuidValue!)").run()
            let cached = FrozenTestRoomRoutes(values: try await router.existingRoutes(for: [room]))
            let outcomes = try await withThrowingTaskGroup(of: String.self) { tasks in
                for _ in 0..<10 { tasks.addTask { try await run(router, on: owner, operationID: operation) } }
                var values: [String] = []
                for try await value in tasks { values.append(value) }
                return values
            }
            #expect(kind == "redact" ? outcomes.allSatisfy { $0 == "receipt" } : outcomes.filter { $0 == "changed" }.count == 1 && outcomes.filter { $0 == "replay" }.count == 9)
            #expect(try await count("im." + table, on: ownerSQL) == 1)
            try await ownerSQL.raw("UPDATE im.rooms SET owner_epoch=1 WHERE room_id=\(bind: room.uuidValue!)").run()
            try await sql.raw("UPDATE im.rooms SET owner_epoch=1 WHERE room_id=\(bind: room.uuidValue!)").run()
            for op in [operation, UUID()] {
                await #expect(throws: RoomOwnerFenceError.ownerChanged) { _ = try await run(cached, on: owner, operationID: op, colocated: true) }
            }
            #expect(try await run(router, on: owner, operationID: operation) == (kind == "redact" ? "receipt" : "replay"))
            try await ownerSQL.raw("UPDATE im.rooms SET room_shard_id='retired-room-b' WHERE room_id=\(bind: room.uuidValue!)").run()
            await #expect(throws: RoomOwnerFenceError.ownerChanged) { _ = try await run(router, on: owner, operationID: operation) }
            try await ownerSQL.raw("UPDATE im.rooms SET room_shard_id='room-b' WHERE room_id=\(bind: room.uuidValue!)").run()
            await #expect(throws: RoomOwnerFenceError.ownerChanged) { _ = try await run(router, on: control, operationID: operation) }
            try await sql.raw("UPDATE im.rooms SET room_shard_id='unregistered' WHERE room_id=\(bind: room.uuidValue!)").run()
            await #expect(throws: RoomShardStorageRegistryError.unknownShardID) { _ = try await run(router, on: owner, operationID: operation) }
            try await sql.raw("UPDATE im.rooms SET room_shard_id='room-b' WHERE room_id=\(bind: room.uuidValue!)").run()
            // This is an already committed operation. It must still wait for
            // the room fence, and observe epoch changes while acquiring it.
            let barrier = InviteImportTestBarrier()
            let holder = Task {
                try await owner.transaction { transaction in
                    let locked = try #require(transaction as? any SQLDatabase)
                    try await locked.raw("SELECT room_id FROM im.rooms WHERE room_id=\(bind: room.uuidValue!) FOR UPDATE").run()
                    await barrier.hold()
                    try await locked.raw("UPDATE im.rooms SET owner_epoch=2 WHERE room_id=\(bind: room.uuidValue!)").run()
                }
            }
            await barrier.waitUntilHeld()
            let replay = Task { try await run(router, on: owner, operationID: operation) }
            do {
                var waiting = false
                for _ in 0..<1000 {
                    waiting = try await ownerSQL.raw("SELECT COUNT(*) AS value FROM pg_stat_activity WHERE datname=current_database() AND wait_event_type='Lock' AND query LIKE '%SELECT room_shard_id, owner_epoch FROM im.rooms%'").first(decoding: CountRow.self)?.value == 1
                    if waiting { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(waiting)
                guard waiting else { throw TestConfigurationError.schemaAlreadyExists }
                try await sql.raw("UPDATE im.rooms SET owner_epoch=2 WHERE room_id=\(bind: room.uuidValue!)").run()
                await barrier.release(); try await holder.value
                await #expect(throws: RoomOwnerFenceError.ownerChanged) { _ = try await replay.value }
            } catch {
                await barrier.release(); _ = try? await holder.value; _ = try? await replay.value
                throw error
            }
            #expect(try await run(router, on: owner, operationID: operation) == (kind == "redact" ? "receipt" : "replay"))
            #expect(try await ownerSQL.raw("SELECT COUNT(*) AS value FROM im.\(unsafeRaw: table)").first(decoding: CountRow.self)?.value == 1)
            #expect(try await ownerSQL.raw("SELECT room_sequence AS value FROM im.rooms WHERE room_id=\(bind: room.uuidValue!)").first(decoding: CountRow.self)?.value == sequenceBefore.map { $0 + 1 })
            #expect(try await ownerSQL.raw("SELECT COUNT(*) AS value FROM im.public_user_profiles").first(decoding: CountRow.self)?.value == 0)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.\(unsafeRaw: table)").first(decoding: CountRow.self)?.value == 0)
            #expect(try await ownerSQL.raw("SELECT COUNT(*) AS value FROM im.moderation_audit_entries").first(decoding: CountRow.self)?.value == 1)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.moderation_audit_entries").first(decoding: CountRow.self)?.value == 0)
        }
    }

}

private actor PasswordCredentialTransitionWorker: PasswordHashing {
    let worker: PasswordHashWorker
    var transition: (@Sendable () async throws -> Void)?
    init(worker: PasswordHashWorker) { self.worker = worker }
    func arm(_ transition: @escaping @Sendable () async throws -> Void) { self.transition = transition }
    func hash(_ password: String) async throws -> String { try await worker.hash(password) }
    func verify(_ password: String, created digest: String) async throws -> Bool {
        let result = try await worker.verify(password, created: digest)
        if result, let transition {
            self.transition = nil
            try await transition()
        }
        return result
    }
}

private final class LegacyMediaTestClock: Sendable {
    private let value: Mutex<Date>
    init(_ now: Date) { value = Mutex(now) }
    func now() -> Date { value.withLock { $0 } }
    func advance(by seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
}
private actor LegacyMediaTransitionProvider: MediaObjectProvider {
    let transition: @Sendable () async throws -> Void
    private(set) var calls = 0
    init(transition: @escaping @Sendable () async throws -> Void) { self.transition = transition }
    func issueDownloadTarget(mediaID: MediaID, expiresAt: Date) async throws -> ResourceTransferPlan {
        calls += 1
        try await transition()
        return try resourceDownloadTestPlan(url: URL(string: "https://media.invalid/test")!, expiresAt: expiresAt)
    }
}
