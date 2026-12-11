import FluentPostgresDriver
import Foundation
import IMCore
@testable import IMServerContracts
@testable import IMServerInfrastructure
import Logging
import NIOCore
import NIOEmbedded
import SQLKit
import Synchronization
import Testing

struct PostgresGatewayAuthenticatorTests {
    @Test("invalid activity clocks preserve the write interval and recover without a stale deadline",
          arguments: [false, true], [Double.nan, .infinity, -.infinity,
              .greatestFiniteMagnitude, -.greatestFiniteMagnitude,
              1e14, -1e14, -210_866_803_201, 9_224_318_015_970])
    func activityClockRecovery(seeded: Bool, seconds: Double) throws {
        let gate = DeviceActivityWriteGate(interval: 60)
        let device = DeviceID(uuid: UUID())
        let newcomer = DeviceID(uuid: UUID())
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        if seeded { #expect(gate.shouldWrite(deviceID: device, at: start)) }

        let invalid = Date(timeIntervalSince1970: seconds)
        #expect(!gate.shouldWrite(deviceID: device, at: invalid))
        #expect(!gate.shouldWrite(deviceID: newcomer, at: invalid))
        #expect(gate.shouldWrite(deviceID: newcomer, at: start))
        #expect(gate.shouldWrite(deviceID: device, at: start) == !seeded)
        #expect(!gate.shouldWrite(deviceID: device, at: start.addingTimeInterval(-1)))
        #expect(!gate.shouldWrite(deviceID: device, at: start.addingTimeInterval(59)))
        #expect(gate.shouldWrite(deviceID: device, at: start.addingTimeInterval(60)))
        #expect(!gate.shouldWrite(deviceID: device, at: start.addingTimeInterval(60)))
        #expect(gate.shouldWrite(deviceID: newcomer, at: start.addingTimeInterval(60)))
    }

    @Test("HMAC token digest is deterministic, keyed, and rejects short secrets")
    func tokenDigest() throws {
        let key = try AccessTokenHMACKey(rawBytes: Data(repeating: 7, count: 32))
        #expect(key.digest("access-token") == key.digest("access-token"))
        #expect(key.digest("access-token") != key.digest("different-token"))
        #expect(key.digest("access-token").count == 64)
        #expect(throws: GatewayAuthenticationError.invalidKeyMaterial) {
            _ = try AccessTokenHMACKey(rawBytes: Data(repeating: 1, count: 31))
        }
    }

    @Test("device activity writes are coalesced without changing authentication")
    func activityWriteGate() throws {
        let gate = DeviceActivityWriteGate(interval: 60)
        let device = try DeviceID("00000000-0000-0000-0000-000000000901")
        let now = Date(timeIntervalSince1970: 1_000)

        #expect(gate.shouldWrite(deviceID: device, at: now))
        #expect(!gate.shouldWrite(deviceID: device, at: now.addingTimeInterval(59)))
        #expect(gate.shouldWrite(deviceID: device, at: now.addingTimeInterval(60)))
    }

    @Test("in-memory rate limiter enforces fixed-window budgets, retry hints, expiry reset, and policy validation")
    func inMemoryRateLimiterFixedWindowAndPolicyValidation() async throws {
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        let current = Mutex(start)
        let key = try AccountEdgeClientRateLimitKey(
            base64Encoded: Data(repeating: 0x42, count: 32).base64EncodedString()
        )
        let limiter = InMemoryAccountEdgeClientRateLimiter(
            policy: try AccountEdgeClientRateLimitPolicy(maximumRequests: 3, window: 60),
            key: key,
            now: { current.withLock { $0 } }
        )
        let address = AccountEdgeClientAddress(validatedAddress: "192.0.2.10")
        let otherAddress = AccountEdgeClientAddress(validatedAddress: "192.0.2.11")
        let identity = AuthenticatedConnection(
            userID: UserID(uuid: UUID()),
            deviceID: DeviceID(uuid: UUID()),
            capabilityProfile: "default"
        )

        // Invalid cost throws .invalidPolicy without consuming quota.
        for badCost in [0, -1, 4] {
            await #expect(throws: AccountEdgeClientRateLimitError.invalidPolicy) {
                _ = try await limiter.consume(identity: identity, scope: "profile", cost: badCost)
            }
        }

        // Fixed-window allowance and retryAfterSeconds calculation.
        #expect(try await limiter.consume(address: address) == .allowed)
        #expect(try await limiter.consume(address: address) == .allowed)
        #expect(try await limiter.consume(address: address) == .allowed)
        #expect(try await limiter.consume(address: address) == .rateLimited(retryAfterSeconds: 60))
        #expect(try await limiter.consume(address: otherAddress) == .allowed)

        // Authenticated scopes track cost independently, latch on saturation, and do not slide windowStartedAt on denial.
        #expect(try await limiter.consume(identity: identity, scope: "profile", cost: 2) == .allowed)
        current.withLock { $0 = start.addingTimeInterval(25) }
        #expect(try await limiter.consume(identity: identity, scope: "profile", cost: 1) == .allowed)
        #expect(try await limiter.consume(identity: identity, scope: "profile", cost: 1) == .rateLimited(retryAfterSeconds: 35))
        #expect(try await limiter.consume(identity: identity, scope: "search", cost: 2) == .allowed)
        #expect(try await limiter.consume(identity: identity, scope: "search", cost: 2) == .rateLimited(retryAfterSeconds: 60))
        #expect(try await limiter.consume(identity: identity, scope: "search", cost: 1) == .rateLimited(retryAfterSeconds: 60))
        #expect(try await limiter.consume(address: address) == .rateLimited(retryAfterSeconds: 35))

        // Invalid clock fails closed without mutating active windows.
        current.withLock { $0 = Date(timeIntervalSince1970: .nan) }
        await #expect(throws: AccountEdgeClientRateLimitError.unavailable) {
            _ = try await limiter.consume(address: address)
        }
        #expect(limiter.purgeExpired() == 0)

        // Window expiry resets quota cleanly.
        current.withLock { $0 = start.addingTimeInterval(59) }
        #expect(try await limiter.consume(address: address) == .rateLimited(retryAfterSeconds: 1))
        current.withLock { $0 = start.addingTimeInterval(60) }
        #expect(try await limiter.consume(address: address) == .allowed)
        #expect(limiter.purgeExpired() == 2)
    }

    @Test("in-memory rate limiter bounds per-stripe memory and evicts oldest updated keys")
    func inMemoryRateLimiterBoundedStripeEviction() async throws {
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        let current = Mutex(start)
        let key = try AccountEdgeClientRateLimitKey(
            base64Encoded: Data(repeating: 0x5a, count: 32).base64EncodedString()
        )
        let limiter = InMemoryAccountEdgeClientRateLimiter(
            policy: try AccountEdgeClientRateLimitPolicy(maximumRequests: 1, window: 60),
            key: key,
            maximumKeysPerStripe: 64,
            now: { current.withLock { $0 } }
        )

        let victim = AccountEdgeClientAddress(validatedAddress: "198.51.100.1")
        #expect(try await limiter.consume(address: victim) == .allowed)
        #expect(try await limiter.consume(address: victim) == .rateLimited(retryAfterSeconds: 60))

        // Insert newer keys within the same active window until every 64-key stripe reaches capacity.
        current.withLock { $0 = start.addingTimeInterval(1) }
        var recent = AccountEdgeClientAddress(validatedAddress: "203.0.113.1")
        for index in 0..<8_192 {
            let b2 = (index >> 8) & 0xff
            let b3 = index & 0xff
            recent = AccountEdgeClientAddress(validatedAddress: "10.99.\(b2).\(b3)")
            #expect(try await limiter.consume(address: recent) == .allowed)
        }

        #expect(limiter.trackedKeyCount <= 64 * 64)
        // Most recent key remains tracked and rate-limited, whereas the oldest key in its stripe was evicted.
        #expect(try await limiter.consume(address: recent) == .rateLimited(retryAfterSeconds: 60))
        #expect(try await limiter.consume(address: victim) == .allowed)
    }

    @Test("SessionTicketCodec issues canonical 126-char imst1 tickets, verifies constant-time MAC, and rejects tampering")
    func sessionTicketCodecWireFormatAndVerification() throws {
        let key = try AccessTokenHMACKey(rawBytes: Data((0..<32).map(UInt8.init)))
        let otherKey = try AccessTokenHMACKey(rawBytes: Data(repeating: 0xAB, count: 32))
        let userID = try UserID("11223344-5566-7788-99aa-bbccddeeff00")
        let deviceID = try DeviceID("00ffeedd-ccbb-aa99-8877-665544332211")
        let issuedMicros: Int64 = 803_315_200_123_456
        let expiresMicros: Int64 = 803_316_100_123_456

        let ticket = try SessionTicketCodec.issue(
            userID: userID,
            deviceID: deviceID,
            issuedAtMicroseconds: issuedMicros,
            expiresAtMicroseconds: expiresMicros,
            credentialControlVersion: 42,
            key: key
        )
        #expect(ticket.hasPrefix("imst1."))
        #expect(ticket.utf8.count == 6 + 120)
        #expect(!ticket.contains("="))
        #expect(!ticket.contains("+"))
        #expect(!ticket.contains("/"))

        let verified = try SessionTicketCodec.verify(ticket, key: key)
        #expect(verified.userID == userID)
        #expect(verified.deviceID == deviceID)
        #expect(verified.issuedAtMicroseconds == issuedMicros)
        #expect(verified.expiresAtMicroseconds == expiresMicros)
        #expect(verified.credentialControlVersion == 42)

        #expect(throws: SessionTicketError.invalidSignature) {
            _ = try SessionTicketCodec.verify(ticket, key: otherKey)
        }
        #expect(throws: SessionTicketError.malformedTicket) {
            _ = try SessionTicketCodec.verify("imst2." + ticket.dropFirst(6), key: key)
        }
        #expect(throws: SessionTicketError.malformedTicket) {
            _ = try SessionTicketCodec.verify(ticket + "A", key: key)
        }
        #expect(throws: SessionTicketError.malformedTicket) {
            _ = try SessionTicketCodec.verify(String(ticket.dropLast()), key: key)
        }
        #expect(throws: SessionTicketError.invalidClaims) {
            _ = try SessionTicketCodec.issue(
                userID: userID,
                deviceID: deviceID,
                issuedAtMicroseconds: issuedMicros,
                expiresAtMicroseconds: issuedMicros,
                credentialControlVersion: 0,
                key: key
            )
        }
        #expect(throws: SessionTicketError.invalidClaims) {
            _ = try SessionTicketCodec.issue(
                userID: userID,
                deviceID: deviceID,
                issuedAtMicroseconds: issuedMicros,
                expiresAtMicroseconds: expiresMicros,
                credentialControlVersion: -1,
                key: key
            )
        }

        // Flipping any character in the 120-char payload fails verification.
        var chars = Array(ticket)
        let lastIndex = chars.count - 1
        chars[lastIndex] = chars[lastIndex] == "A" ? "B" : "A"
        #expect(throws: SessionTicketError.invalidSignature) {
            _ = try SessionTicketCodec.verify(String(chars), key: key)
        }
    }

    @Test("SessionTicketCodec zero-downtime key rotation accepts old keys during transition and rejects after removal")
    func sessionTicketKeyRotationAndVerificationKeyParsing() throws {
        let oldKeyRaw = Data(repeating: 0x11, count: 32)
        let newKeyRaw = Data(repeating: 0x22, count: 32)
        let unrelatedKeyRaw = Data(repeating: 0x33, count: 32)
        let oldKey = try AccessTokenHMACKey(rawBytes: oldKeyRaw)
        let newKey = try AccessTokenHMACKey(rawBytes: newKeyRaw)
        let unrelatedKey = try AccessTokenHMACKey(rawBytes: unrelatedKeyRaw)
        let userID = try UserID("11223344-5566-7788-99aa-bbccddeeff00")
        let deviceID = try DeviceID("00ffeedd-ccbb-aa99-8877-665544332211")
        let issuedMicros: Int64 = 803_315_200_123_456
        let expiresMicros: Int64 = 803_316_100_123_456

        let oldTicket = try SessionTicketCodec.issue(
            userID: userID,
            deviceID: deviceID,
            issuedAtMicroseconds: issuedMicros,
            expiresAtMicroseconds: expiresMicros,
            credentialControlVersion: 7,
            key: oldKey
        )
        let newTicket = try SessionTicketCodec.issue(
            userID: userID,
            deviceID: deviceID,
            issuedAtMicroseconds: issuedMicros,
            expiresAtMicroseconds: expiresMicros,
            credentialControlVersion: 8,
            key: newKey
        )

        // During rotation: primary = newKey, verificationKeys = [oldKey]. Both tickets validate.
        let rotationKeys = [newKey, oldKey]
        let verifiedOld = try SessionTicketCodec.verify(oldTicket, keys: rotationKeys)
        #expect(verifiedOld.userID == userID)
        #expect(verifiedOld.deviceID == deviceID)
        #expect(verifiedOld.credentialControlVersion == 7)

        let verifiedNew = try SessionTicketCodec.verify(newTicket, keys: rotationKeys)
        #expect(verifiedNew.credentialControlVersion == 8)

        // Unrelated key still fails.
        #expect(throws: SessionTicketError.invalidSignature) {
            _ = try SessionTicketCodec.verify(oldTicket, keys: [newKey, unrelatedKey])
        }

        // After rotation completes and oldKey is removed, oldTicket is rejected while newTicket still passes.
        #expect(throws: SessionTicketError.invalidSignature) {
            _ = try SessionTicketCodec.verify(oldTicket, keys: [newKey])
        }
        #expect(try SessionTicketCodec.verify(newTicket, keys: [newKey]).credentialControlVersion == 8)
        #expect(throws: SessionTicketError.invalidSignature) {
            _ = try SessionTicketCodec.verify(newTicket, keys: [])
        }

        // Comma-separated env parsing for IM_ACCESS_TOKEN_HMAC_VERIFICATION_KEYS_BASE64.
        #expect(try AccessTokenHMACKey.parseVerificationKeys(commaSeparatedBase64: nil).isEmpty)
        #expect(try AccessTokenHMACKey.parseVerificationKeys(commaSeparatedBase64: "   ").isEmpty)
        let parsed = try AccessTokenHMACKey.parseVerificationKeys(
            commaSeparatedBase64: " \(oldKeyRaw.base64EncodedString()) , \(unrelatedKeyRaw.base64EncodedString()) "
        )
        #expect(parsed.count == 2)
        #expect(try SessionTicketCodec.verify(oldTicket, keys: [newKey] + parsed).credentialControlVersion == 7)

        #expect(throws: GatewayAuthenticationError.invalidKeyMaterial) {
            _ = try AccessTokenHMACKey.parseVerificationKeys(
                commaSeparatedBase64: "\(oldKeyRaw.base64EncodedString()),"
            )
        }
        #expect(throws: GatewayAuthenticationError.invalidKeyMaterial) {
            _ = try AccessTokenHMACKey.parseVerificationKeys(
                commaSeparatedBase64: Data(repeating: 0xAA, count: 16).base64EncodedString()
            )
        }
    }

    @Test("DeviceActivityBatchFlusher coalesces per-device timestamps, bounds capacity, and counts SQL errors")
    func deviceActivityBatchFlusherCoalescesBoundsAndCountsErrors() async throws {
        let db = StubActivityBatchSQLDatabase()
        let flusher = DeviceActivityBatchFlusher(
            maxPendingDevices: 2,
            maxBatchSize: 256,
            flushThreshold: 128,
            flushInterval: .seconds(60)
        )
        let user = UUID()
        let dev1 = UUID()
        let dev2 = UUID()
        let dev3 = UUID()
        let t1 = Date(timeIntervalSince1970: 1_750_000_000)
        let t2 = t1.addingTimeInterval(30)
        let t3 = t1.addingTimeInterval(60)

        // Coalesce dev1 to max(t1, t2) = t2, then add dev2 and dev3 which evicts oldest (dev1).
        flusher.enqueue(database: db, schema: "im", userID: user, deviceID: dev1, lastActiveAt: t1)
        flusher.enqueue(database: db, schema: "im", userID: user, deviceID: dev1, lastActiveAt: t2)
        flusher.enqueue(database: db, schema: "im", userID: user, deviceID: dev2, lastActiveAt: t2)
        flusher.enqueue(database: db, schema: "im", userID: user, deviceID: dev3, lastActiveAt: t3)
        #expect(flusher.droppedCount == 1)

        await flusher.flushForTesting()
        #expect(flusher.pendingCount == 0)
        #expect(flusher.flushedBatchCount == 1)
        #expect(flusher.errorCount == 0)
        let batches = db.recordedBatches()
        #expect(batches.count == 1)
        #expect(batches[0].sql.contains("im_gateway_touch_activity"))
        #expect(batches[0].sql.contains("unnest("))
        #expect(batches[0].deviceIDs.count == 2)
        #expect(Set(batches[0].deviceIDs) == Set([dev2, dev3]))

        // Non-cancellation SQL errors increment errorCount cleanly instead of swallowing silently.
        db.setFailNext(true)
        flusher.enqueue(database: db, schema: "im", userID: user, deviceID: dev1, lastActiveAt: t3)
        await flusher.flushForTesting()
        #expect(flusher.errorCount == 1)
        #expect(flusher.flushedBatchCount == 1)
    }

    @Test("InMemoryLivePresenceStore enforces per-user/device caps, 0-DB renewal, publication suppression, and batch removal")
    func inMemoryLivePresenceStoreLifecycle() async throws {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let current = Mutex(base)
        let store = try InMemoryLivePresenceStore(onlineLease: 30, clock: { current.withLock { $0 } })
        let userA = UserID(uuid: UUID())
        let userB = UserID(uuid: UUID())
        let devA1 = DeviceID(uuid: UUID())
        let devA2 = DeviceID(uuid: UUID())
        let devB1 = DeviceID(uuid: UUID())
        let idA1 = AuthenticatedConnection(userID: userA, deviceID: devA1, capabilityProfile: "base")
        let idA2 = AuthenticatedConnection(userID: userA, deviceID: devA2, capabilityProfile: "base")
        let idB1 = AuthenticatedConnection(userID: userB, deviceID: devB1, capabilityProfile: "base")
        let policy = AuthenticatedConnectionAdmissionPolicy(maximumConnectionsPerDevice: 1, maximumConnectionsPerUser: 2)

        let c1 = UUID(), c2 = UUID(), c3 = UUID(), cB = UUID()
        store.setOnlinePresencePreference(for: userA, allowsOnlinePresence: false)

        let r1 = try await store.admitConnectionRefresh(
            identity: idA1, connectionID: c1, publicationSuppressed: false, policy: policy, now: base
        )
        #expect(r1.outcome == .accepted(expiresAt: base.addingTimeInterval(30)))
        #expect(!r1.allowsOnlinePresence)
        #expect(r1.remainingLeaseSeconds == 30)

        // Device cap = 1 blocks second connection on devA1, but allows devA2 up to user cap = 2.
        let rDupDevice = try await store.admitConnectionRefresh(
            identity: idA1, connectionID: UUID(), publicationSuppressed: false, policy: policy, now: base
        )
        #expect(rDupDevice.outcome == .rejected)

        let r2 = try await store.admitConnectionRefresh(
            identity: idA2, connectionID: c2, publicationSuppressed: true, policy: policy, now: base
        )
        #expect(r2.outcome == .accepted(expiresAt: base.addingTimeInterval(30)))

        // Cross-user connectionID collision throws corruptPersistenceState.
        await #expect(throws: LiveActivityStoreError.corruptPersistenceState) {
            _ = try await store.admitConnectionRefresh(
                identity: idB1, connectionID: c1, publicationSuppressed: false, policy: policy, now: base
            )
        }

        _ = try await store.admitConnectionRefresh(
            identity: idB1, connectionID: cB, publicationSuppressed: false, policy: policy, now: base
        )
        #expect(store.latestVisibleExpiry(for: userA, now: base) == base.addingTimeInterval(30))

        // Suppressing c1 leaves userA with no non-suppressed active connections.
        store.setOnlinePresencePreference(for: userA, allowsOnlinePresence: true)
        let obs = try await store.setPresencePublication(identity: idA1, connectionID: c1, suppressed: true, now: base)
        #expect(!obs.isOnline && obs.expiresAt == base)
        #expect(store.latestVisibleExpiry(for: userA, now: base) == nil)

        let unsuppressed = try await store.setPresencePublication(identity: idA1, connectionID: c1, suppressed: false, now: base)
        #expect(unsuppressed.isOnline && unsuppressed.expiresAt == base.addingTimeInterval(30))

        // Advance clock by 10s and batch-renew c1, cB, and unknown c3.
        current.withLock { $0 = base.addingTimeInterval(10) }
        let renewed = try await store.renewConnections([
            .init(identity: idA1, connectionID: c1, now: base.addingTimeInterval(10)),
            .init(identity: idB1, connectionID: cB, now: base.addingTimeInterval(10)),
            .init(identity: idA2, connectionID: c3, now: base.addingTimeInterval(10)),
        ])
        #expect(renewed[c1]?.outcome == .accepted(expiresAt: base.addingTimeInterval(40)))
        #expect(renewed[cB]?.outcome == .accepted(expiresAt: base.addingTimeInterval(40)))
        #expect(renewed[c3]?.outcome == .rejected)

        // Advance past c2's original 30s lease (to base + 35): c2 is expired, c1 is still active until base + 40.
        current.withLock { $0 = base.addingTimeInterval(35) }
        let expiredRenew = try await store.renewConnections([
            .init(identity: idA2, connectionID: c2, now: base.addingTimeInterval(35))
        ])
        #expect(expiredRenew[c2]?.outcome == .rejected)

        let removed = try await store.removePresenceBatch([
            .init(identity: idA1, connectionID: c1),
            .init(identity: idB1, connectionID: cB),
        ], now: base.addingTimeInterval(35))
        #expect(removed == [c1: false, cB: false])
    }

    @Test("InMemoryLivePresenceStore evicts disconnected users, expires bounded preferences, and cleans up expired leases")
    func inMemoryLivePresenceStoreEvictsUsersExpiresPreferencesAndSweepsLeases() async throws {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let current = Mutex(base)
        let store = try InMemoryLivePresenceStore(
            onlineLease: 30,
            clock: { current.withLock { $0 } },
            preferenceTTL: 30,
            maxPreferenceEntries: 128
        )
        let userA = UserID(uuid: UUID())
        let userB = UserID(uuid: UUID())
        let idA = AuthenticatedConnection(userID: userA, deviceID: DeviceID(uuid: UUID()), capabilityProfile: "base")
        let idB = AuthenticatedConnection(userID: userB, deviceID: DeviceID(uuid: UUID()), capabilityProfile: "base")
        let policy = AuthenticatedConnectionAdmissionPolicy(maximumConnectionsPerDevice: 2, maximumConnectionsPerUser: 4)

        // 1. Disconnecting a user with a cached privacy preference evicts state.users[userID] immediately.
        store.setOnlinePresencePreference(for: userA, allowsOnlinePresence: false)
        let c1 = UUID()
        _ = try await store.admitConnectionRefresh(
            identity: idA, connectionID: c1, publicationSuppressed: false, policy: policy, now: base
        )
        #expect(store.trackedUserCountForTesting == 1)
        #expect(store.trackedOwnerCountForTesting == 1)
        let stillOnline = try await store.removePresence(identity: idA, connectionID: c1, now: base)
        #expect(!stillOnline)
        #expect(store.trackedUserCountForTesting == 0)
        #expect(store.trackedOwnerCountForTesting == 0)
        #expect(store.cachedOnlinePresencePreference(for: userA) == false)

        // 2. Preference TTL expires so cross-process DB updates are picked up.
        current.withLock { $0 = base.addingTimeInterval(31) }
        #expect(store.cachedOnlinePresencePreference(for: userA) == nil)

        // 3. Preference cache stays strictly bounded by maxPreferenceEntries.
        for _ in 0..<1_000 {
            store.setOnlinePresencePreference(for: UserID(uuid: UUID()), allowsOnlinePresence: true)
        }
        #expect(store.cachedPreferenceCountForTesting <= 128)

        // 4. Expired leases are removed on renewConnections and by sweepExpired.
        let t1 = base.addingTimeInterval(40)
        current.withLock { $0 = t1 }
        let cA = UUID(), cB = UUID()
        _ = try await store.admitConnectionRefresh(
            identity: idA, connectionID: cA, publicationSuppressed: false, policy: policy, now: t1
        )
        _ = try await store.admitConnectionRefresh(
            identity: idB, connectionID: cB, publicationSuppressed: false, policy: policy, now: t1
        )
        #expect(store.trackedUserCountForTesting == 2)
        #expect(store.trackedOwnerCountForTesting == 2)

        let t2 = t1.addingTimeInterval(35)
        current.withLock { $0 = t2 }
        let renewExpired = try await store.renewConnections([
            .init(identity: idA, connectionID: cA, now: t2)
        ])
        #expect(renewExpired[cA]?.outcome == .rejected)
        #expect(store.trackedUserCountForTesting == 1)
        #expect(store.trackedOwnerCountForTesting == 1)

        let swept = store.sweepExpired(now: t2)
        #expect(swept == 1)
        #expect(store.trackedUserCountForTesting == 0)
        #expect(store.trackedOwnerCountForTesting == 0)
    }

    @Test("SessionRevocationFloorCache prunes expired revocations, refreshes control versions, and shrinks disabledUsers")
    func sessionRevocationFloorCachePrunesOldRevocationsRefreshesControlVersionsAndShrinksDisabledUsers() async throws {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let current = Mutex(base)
        let db = StubRevocationSQLDatabase()
        let cache = SessionRevocationFloorCache(
            revocationRetentionWindow: 3_600,
            now: { current.withLock { $0 } }
        )

        let activeUser = UUID()
        let activeDevice = UUID()
        let disabledUser = UUID()
        let disabledDevice = UUID()
        let oldAuthDevice = UUID()
        let recentAuthDevice = UUID()
        let oldEventDevice = UUID()
        let recentEventDevice = UUID()

        db.mutate { state in
            state.disabledUsers = [disabledUser]
            state.revokedAuthDevices = [
                (oldAuthDevice, base.addingTimeInterval(-7_200)),
                (recentAuthDevice, base.addingTimeInterval(-600)),
            ]
            state.revocationEvents = [
                (1, oldEventDevice, base.addingTimeInterval(-5_000)),
                (2, recentEventDevice, base.addingTimeInterval(-300)),
            ]
            state.controlVersions = [
                (activeUser, activeDevice, 3, base.addingTimeInterval(-10)),
                (activeUser, recentEventDevice, 5, base.addingTimeInterval(-300)),
            ]
        }

        // 1. Bootstrap ignores old revocations outside retention window and loads recent ones + control versions.
        let initialVersion = try await cache.validateAndResolveControlVersion(
            database: db,
            schema: "im",
            userID: activeUser,
            deviceID: activeDevice,
            ticketControlVersion: 1,
            refreshInterval: .zero,
            now: base
        )
        #expect(initialVersion == 3)
        #expect(cache.trackedRevokedDeviceCountForTesting() == 2)
        #expect(cache.trackedDisabledUserCountForTesting() == 1)

        // Recent revoked devices and disabled user are rejected.
        await #expect(throws: GatewayAuthenticationError.unauthenticated) {
            _ = try await cache.validateAndResolveControlVersion(
                database: db,
                schema: "im",
                userID: activeUser,
                deviceID: recentAuthDevice,
                ticketControlVersion: 1,
                refreshInterval: .seconds(60),
                now: base
            )
        }
        await #expect(throws: GatewayAuthenticationError.unauthenticated) {
            _ = try await cache.validateAndResolveControlVersion(
                database: db,
                schema: "im",
                userID: activeUser,
                deviceID: recentEventDevice,
                ticketControlVersion: 1,
                refreshInterval: .seconds(60),
                now: base
            )
        }
        // Also exercise in-process disable hook before re-enabling in DB.
        cache.recordAccountDisabled(userID: disabledUser)
        await #expect(throws: GatewayAuthenticationError.unauthenticated) {
            _ = try await cache.validateAndResolveControlVersion(
                database: db,
                schema: "im",
                userID: disabledUser,
                deviceID: disabledDevice,
                ticketControlVersion: 1,
                refreshInterval: .seconds(60),
                now: base
            )
        }

        // 2. Cross-process control version bump + account re-enable + time advancing past retention window.
        let later = base.addingTimeInterval(3_500)
        current.withLock { $0 = later }
        db.mutate { state in
            state.disabledUsers.remove(disabledUser)
            state.controlVersions = [
                (activeUser, activeDevice, 9, later),
                // Old row from bootstrap must not resurrect pruned device into knownDevicesByUser.
                (activeUser, recentEventDevice, 5, base.addingTimeInterval(-300)),
            ]
        }

        let bumpedVersion = try await cache.validateAndResolveControlVersion(
            database: db,
            schema: "im",
            userID: activeUser,
            deviceID: activeDevice,
            ticketControlVersion: 1,
            refreshInterval: .zero,
            now: later
        )
        #expect(bumpedVersion == 9)
        #expect(cache.cachedControlVersionForTesting(userID: activeUser, deviceID: activeDevice) == 9)

        // Old revocations beyond retention are pruned without resurrecting into knownDevicesByUser,
        // and disabledUsers shrinks after re-enable.
        #expect(cache.trackedRevokedDeviceCountForTesting() == 0)
        #expect(cache.trackedDisabledUserCountForTesting() == 0)
        #expect(cache.trackedKnownDeviceCountForTesting() == 1)

        let reenabledVersion = try await cache.validateAndResolveControlVersion(
            database: db,
            schema: "im",
            userID: disabledUser,
            deviceID: disabledDevice,
            ticketControlVersion: 2,
            refreshInterval: .seconds(60),
            now: later
        )
        #expect(reenabledVersion == 2)

        // A subsequent delta refresh with no new control-version updates returns 0 rows via tuple cursor.
        let steadyVersion = try await cache.validateAndResolveControlVersion(
            database: db,
            schema: "im",
            userID: activeUser,
            deviceID: activeDevice,
            ticketControlVersion: 1,
            refreshInterval: .zero,
            now: later
        )
        #expect(steadyVersion == 9)
        var deltaCounts: [Int] = []
        db.mutate { deltaCounts = $0.controlVersionDeltaRowCounts }
        #expect(deltaCounts == [0, 1, 0, 0])
    }
}

private final class StubRevocationSQLDatabase: SQLDatabase, @unchecked Sendable {
    struct State: Sendable {
        var disabledUsers: Set<UUID> = []
        var activeSpecialAccounts: Set<UUID> = []
        var revokedAuthDevices: [(deviceID: UUID, revokedAt: Date)] = []
        var revocationEvents: [(eventID: Int64, deviceID: UUID, createdAt: Date)] = []
        var controlVersions: [(userID: UUID, deviceID: UUID, latestChangeVersion: Int64, updatedAt: Date)] = []
        var controlVersionDeltaRowCounts: [Int] = []
    }

    let logger = Logger(label: "StubRevocationSQLDatabase")
    let eventLoop: any EventLoop = EmbeddedEventLoop()
    let dialect: any SQLDialect = PostgresDialect()
    let queryLogLevel: Logger.Level? = nil

    private let state = Mutex(State())

    func mutate(_ body: (inout State) -> Void) {
        state.withLock { body(&$0) }
    }

    func execute(
        sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> ()
    ) -> EventLoopFuture<Void> {
        let rows = evaluate(query: query)
        for row in rows {
            onRow(row)
        }
        return eventLoop.makeSucceededFuture(())
    }

    func execute(
        sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> ()
    ) async throws {
        let rows = evaluate(query: query)
        for row in rows {
            onRow(row)
        }
    }

    private func evaluate(query: any SQLExpression) -> [StubSQLRow] {
        var serializer = SQLSerializer(database: self)
        query.serialize(to: &serializer)
        let sql = serializer.sql
        let binds = serializer.binds
        let snapshot = state.withLock { $0 }

        if sql.contains("im_gateway_revocation_cache_disables") {
            return snapshot.disabledUsers.map { StubSQLRow(["user_id": $0]) }
        }
        if sql.contains("im_gateway_revocation_cache_specials") {
            return snapshot.activeSpecialAccounts.map { StubSQLRow(["account_user_id": $0]) }
        }
        if sql.contains("im_gateway_revocation_cache_auth_devices_bootstrap") {
            let cutoff = binds.compactMap { $0 as? Date }.first ?? .distantPast
            return snapshot.revokedAuthDevices
                .filter { $0.revokedAt >= cutoff }
                .map { StubSQLRow(["device_id": $0.deviceID, "revoked_at": $0.revokedAt]) }
        }
        if sql.contains("im_gateway_revocation_cache_events_bootstrap") {
            let cutoff = binds.compactMap { $0 as? Date }.first ?? .distantPast
            return snapshot.revocationEvents
                .filter { $0.createdAt >= cutoff }
                .sorted { $0.eventID < $1.eventID }
                .map { StubSQLRow(["event_id": $0.eventID, "device_id": $0.deviceID, "created_at": $0.createdAt]) }
        }
        if sql.contains("im_gateway_revocation_cache_events_delta") {
            let lastEventID = binds.compactMap { $0 as? Int64 }.first ?? 0
            let cutoff = binds.compactMap { $0 as? Date }.first ?? .distantPast
            return snapshot.revocationEvents
                .filter { $0.eventID > lastEventID && $0.createdAt >= cutoff }
                .sorted { $0.eventID < $1.eventID }
                .map { StubSQLRow(["event_id": $0.eventID, "device_id": $0.deviceID, "created_at": $0.createdAt]) }
        }
        if sql.contains("im_gateway_revocation_cache_control_versions_delta") {
            let dates = binds.compactMap { $0 as? Date }
            let uuids = binds.compactMap { $0 as? UUID }
            let cutoff = dates.first ?? .distantPast
            let cursorDate = dates.count > 1 ? dates[1] : .distantPast
            let cursorUser = uuids.first?.uuidString.lowercased() ?? ""
            let cursorDevice = uuids.count > 1 ? uuids[1].uuidString.lowercased() : ""
            let matched = snapshot.controlVersions
                .filter { row in
                    guard row.updatedAt >= cutoff else { return false }
                    if row.updatedAt != cursorDate { return row.updatedAt > cursorDate }
                    let u = row.userID.uuidString.lowercased()
                    if u != cursorUser { return u > cursorUser }
                    return row.deviceID.uuidString.lowercased() > cursorDevice
                }
                .sorted { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
                    let lu = lhs.userID.uuidString.lowercased(), ru = rhs.userID.uuidString.lowercased()
                    if lu != ru { return lu < ru }
                    return lhs.deviceID.uuidString.lowercased() < rhs.deviceID.uuidString.lowercased()
                }
            state.withLock { $0.controlVersionDeltaRowCounts.append(matched.count) }
            return matched.map {
                StubSQLRow([
                    "user_id": $0.userID,
                    "device_id": $0.deviceID,
                    "latest_change_version": $0.latestChangeVersion,
                    "updated_at": $0.updatedAt,
                ])
            }
        }
        if sql.contains("im_gateway_revocation_cache_control_versions") {
            let cutoff = binds.compactMap { $0 as? Date }.first ?? .distantPast
            return snapshot.controlVersions
                .filter { $0.updatedAt >= cutoff }
                .sorted { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
                    let lu = lhs.userID.uuidString.lowercased(), ru = rhs.userID.uuidString.lowercased()
                    if lu != ru { return lu < ru }
                    return lhs.deviceID.uuidString.lowercased() < rhs.deviceID.uuidString.lowercased()
                }
                .map {
                    StubSQLRow([
                        "user_id": $0.userID,
                        "device_id": $0.deviceID,
                        "latest_change_version": $0.latestChangeVersion,
                        "updated_at": $0.updatedAt,
                    ])
                }
        }
        return []
    }
}

private struct StubSQLRow: SQLRow, @unchecked Sendable {
    private let values: [String: Any]

    init(_ values: [String: Any]) {
        self.values = values
    }

    var allColumns: [String] { Array(values.keys) }

    func contains(column: String) -> Bool {
        values[column] != nil
    }

    func decodeNil(column: String) throws -> Bool {
        values[column] == nil
    }

    func decode<D: Decodable>(column: String, as type: D.Type) throws -> D {
        guard let raw = values[column] else {
            throw DecodingError.keyNotFound(
                StubCodingKey(stringValue: column),
                .init(codingPath: [], debugDescription: "Missing column \(column)")
            )
        }
        guard let typed = raw as? D else {
            throw DecodingError.typeMismatch(
                type,
                .init(codingPath: [], debugDescription: "Type mismatch for column \(column)")
            )
        }
        return typed
    }

    private struct StubCodingKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

private final class StubActivityBatchSQLDatabase: SQLDatabase, @unchecked Sendable {
    struct BatchRecord: Sendable {
        let sql: String
        let deviceIDs: [UUID]
    }

    private struct State: Sendable {
        var failNext: Bool = false
        var batches: [BatchRecord] = []
    }

    private struct SyntheticFailure: Error {}

    let logger = Logger(label: "StubActivityBatchSQLDatabase")
    let eventLoop: any EventLoop = EmbeddedEventLoop()
    let dialect: any SQLDialect = PostgresDialect()
    let queryLogLevel: Logger.Level? = nil

    private let state = Mutex(State())

    func setFailNext(_ value: Bool) {
        state.withLock { $0.failNext = value }
    }

    func recordedBatches() -> [BatchRecord] {
        state.withLock { $0.batches }
    }

    func execute(
        sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> ()
    ) -> EventLoopFuture<Void> {
        do {
            try record(query: query)
            return eventLoop.makeSucceededFuture(())
        } catch {
            return eventLoop.makeFailedFuture(error)
        }
    }

    func execute(
        sql query: any SQLExpression,
        _ onRow: @escaping @Sendable (any SQLRow) -> ()
    ) async throws {
        try record(query: query)
    }

    private func record(query: any SQLExpression) throws {
        var serializer = SQLSerializer(database: self)
        query.serialize(to: &serializer)
        let sql = serializer.sql
        let uuidArrays = serializer.binds.compactMap { $0 as? [UUID] }
        let deviceIDs = uuidArrays.count >= 2 ? uuidArrays[1] : []
        try state.withLock { state in
            if state.failNext {
                state.failNext = false
                throw SyntheticFailure()
            }
            state.batches.append(BatchRecord(sql: sql, deviceIDs: deviceIDs))
        }
    }
}
