import IMServerContracts
import Foundation
import IMCore

/// Applies the short discovery lifetime around the existing exact lookup policy.
/// Authorization is rechecked after the directory I/O; no CDN/storage dependency.
public struct PublicIdentityResolutionService: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let directory: any PublicIdentityDirectoryReading
    private let now: @Sendable () -> Date

    public init(authenticator: any GatewayAuthenticator, directory: any PublicIdentityDirectoryReading,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.authenticator = authenticator; self.directory = directory; self.now = now
    }

    public func resolve(handle: PublicHandle, accessToken: String, deviceID: DeviceID) async throws -> PublicIdentityResolution? {
        let observed = now()
        let actor = try await authenticator.authenticateSession(accessToken: accessToken, deviceID: deviceID)
        try Task.checkCancellation()
        guard actor.expiresAt.map({ $0 > observed }) ?? true else { throw GatewayAuthenticationError.unauthenticated }
        guard let identity = try await directory.resolve(handle: handle, actorUserID: actor.userID) else { return nil }
        try Task.checkCancellation()
        guard identity.handle == handle else { throw PublicIdentityDirectoryError.unavailable }
        let current = try await authenticator.authenticateSession(accessToken: accessToken, deviceID: deviceID)
        try Task.checkCancellation()
        guard current.userID == actor.userID else { throw GatewayAuthenticationError.unauthenticated }
        let emitted = now()
        let maximumEnd = observed.addingTimeInterval(Double(PublicIdentityResolution.maximumLifetimeMilliseconds) / 1_000)
        let validUntil = min(maximumEnd, actor.expiresAt ?? maximumEnd, current.expiresAt ?? maximumEnd)
        guard emitted >= observed, validUntil > emitted else { throw PublicIdentityDirectoryError.unavailable }
        return try .init(identity: identity, actorUserID: actor.userID, deviceID: deviceID,
            observedAt: observed, validUntil: validUntil, serverNow: emitted)
    }
}
