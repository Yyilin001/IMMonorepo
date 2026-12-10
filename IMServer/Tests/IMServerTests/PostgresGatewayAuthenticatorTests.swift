import Foundation
import IMCore
@testable import IMServerContracts
@testable import IMServerInfrastructure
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
}
