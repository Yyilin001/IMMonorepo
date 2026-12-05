import Foundation
import IMCore
import IMClientKit

// Explicit synthetic capability for fake credential factories in this test
// target only. Production initializers require a server-issued value.
let fixtureRevocationCredential = try! DeviceRevocationCredential(rawValue: "im-revoke-v1." + String(repeating: "A", count: 43))
let fixtureRevocationExpiry = Date(timeIntervalSince1970: 4_102_444_800)

extension AuthCredentials {
    init(userID: UserID, deviceID: DeviceID, accessToken: String, accessTokenExpiresAt: Date, refreshCredential: String) throws {
        try self.init(userID: userID, deviceID: deviceID, accessToken: accessToken, accessTokenExpiresAt: accessTokenExpiresAt,
            refreshCredential: refreshCredential, revocationCredential: fixtureRevocationCredential,
            revocationCredentialExpiresAt: fixtureRevocationExpiry)
    }
}

extension RefreshRequest {
    init(userID: UserID, deviceID: DeviceID, refreshCredential: String, operationID: UUID) {
        self.init(userID: userID, deviceID: deviceID, refreshCredential: refreshCredential,
            revocationCredential: fixtureRevocationCredential, operationID: operationID)
    }
}

// These tests explicitly keep revocation work in memory; production requires
// its independently durable store at the composition boundary.
actor FixtureRevocationScheduler: DeviceRevocationScheduling {
    private(set) var intents: [UUID: DeviceRevocationIntent] = [:]
    func enqueue(_ intent: DeviceRevocationIntent) throws {
        if let prior = intents[intent.operationID], prior != intent { throw DeviceRevocationStoreError.conflict }
        intents[intent.operationID] = intent
    }
}

extension AuthSession {
    init(credentialStore: any CredentialStore, transport: any AuthTransport,
         makeUUID: @escaping @Sendable () -> UUID = { UUID() },
         now: @escaping @Sendable () -> Date = Date.init) {
        self.init(credentialStore: credentialStore, transport: transport,
            revocationScheduler: FixtureRevocationScheduler(), makeUUID: makeUUID, now: now)
    }
}

actor FixtureIssuedCredentialRecovery: IssuedCredentialRecovering {
    private var receipts: [UUID: DeviceRevocationIntent] = [:]
    func receive(_ credentials: AuthCredentials, operationID: UUID) -> DeviceRevocationIntent {
        let receipt = DeviceRevocationIntent(credentials: credentials, operationID: operationID)
        receipts[operationID] = receipt
        return receipt
    }
    func adopt(_ receipt: DeviceRevocationIntent) { receipts[receipt.operationID] = nil }
    func abandon(_ receipt: DeviceRevocationIntent) { receipts[receipt.operationID] = nil }
}

extension HTTPAccountAssertionDeviceCredentialProvider {
    init(issueEndpoint: URL, assertionProvider: any DeviceBoundAccountAssertionProvider,
         deviceIdentityProvider: any DeviceIdentityProvider,
         operationStore: any DeviceCredentialRegistrationOperationStore,
         registrationMetadata: ClientDeviceRegistrationMetadata = .unknown,
         transport: any AuthHTTPTransport = URLSessionAuthHTTPTransport(),
         makeUUID: @escaping @Sendable () -> UUID = { UUID() }, now: @escaping @Sendable () -> Date = Date.init) throws {
        try self.init(issueEndpoint: issueEndpoint, assertionProvider: assertionProvider,
            deviceIdentityProvider: deviceIdentityProvider, operationStore: operationStore,
            recovery: FixtureIssuedCredentialRecovery(), registrationMetadata: registrationMetadata,
            transport: transport, makeUUID: makeUUID, now: now)
    }
}
