import IMServerContracts
import Foundation
import IMCore
import IMServerInfrastructure
import IMServerHTTP

// Fake issuer responses only. PostgreSQL tests use each real registration's
// independent capability, never this synthetic value.
let fixtureRevocationCredential = try! DeviceRevocationCredential(rawValue: "im-revoke-v1." + String(repeating: "A", count: 43))
let fixtureRevocationExpiry = Date(timeIntervalSince1970: 4_102_444_800)

extension IssuedDeviceCredentials {
    init(userID: UserID, deviceID: DeviceID, accessToken: String, accessTokenExpiresAt: Date, refreshCredential: String) throws {
        try self.init(userID: userID, deviceID: deviceID, accessToken: accessToken, accessTokenExpiresAt: accessTokenExpiresAt,
            refreshCredential: refreshCredential, revocationCredential: fixtureRevocationCredential,
            revocationCredentialExpiresAt: fixtureRevocationExpiry)
    }
}

extension DeviceCredentialRefreshHTTPRequest {
    init(userID: String, deviceID: String, refreshCredential: String, operationID: UUID) {
        self.init(userID: userID, deviceID: deviceID, refreshCredential: refreshCredential,
            revocationCredential: fixtureRevocationCredential, operationID: operationID)
    }
}
