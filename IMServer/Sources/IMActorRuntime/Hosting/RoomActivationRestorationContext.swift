import IMActorContracts

/// Native capability issued for one physically owned restoration. It cannot be
/// decoded from a remote request or reused after that restoration completes.
public struct RoomActivationRestorationContext: Sendable {
    public let token: RoomActivationToken
    public let lifetime: RoomActivationLifetime
    public let deadline: ContinuousClock.Instant
    private let check: @Sendable () async throws -> Void
    package init(token: RoomActivationToken, deadline: ContinuousClock.Instant, lifetime: RoomActivationLifetime,
                 check: @escaping @Sendable () async throws -> Void) {
        self.token = token; self.deadline = deadline; self.lifetime = lifetime; self.check = check
    }
    public func validate() async throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        try await check()
        guard ContinuousClock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
    }
}
