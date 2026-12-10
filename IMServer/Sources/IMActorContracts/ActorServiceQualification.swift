import Foundation
import Synchronization

/// Local permission for one process incarnation. Database ownership and partition leases
/// are verified separately. Only starting a new incarnation creates a new generation.
/// Once expired or explicitly revoked, a qualification latches permanently and can never
/// be resurrected within the same incarnation.
public final class ActorServiceQualification: Sendable {
    public struct Snapshot: Sendable {
        public let generation: UUID
        public let validUntil: ContinuousClock.Instant
    }
    public enum ConfigurationError: Error { case invalidNodeID }
    private struct State: Sendable {
        var validUntil: ContinuousClock.Instant
        var revoked: Bool
    }
    public let localNodeID: String
    private let generation: UUID
    private let state: Mutex<State>

    public convenience init(localNodeID: String) throws {
        try self.init(localNodeID: localNodeID, validUntil: .now + .seconds(3_153_600_000))
    }
    package init(localNodeID: String, validUntil: ContinuousClock.Instant) throws {
        guard !localNodeID.isEmpty, localNodeID.utf8.count <= 128 else { throw ConfigurationError.invalidNodeID }
        self.localNodeID = localNodeID
        self.generation = UUID()
        self.state = Mutex(State(validUntil: validUntil, revoked: false))
    }
    public static func standalone() -> ActorServiceQualification { try! .init(localNodeID: "standalone") }
    public func snapshot() -> Snapshot? {
        let now = ContinuousClock.now
        return state.withLock { state in
            guard !state.revoked else { return nil }
            guard state.validUntil > now else {
                state.revoked = true
                return nil
            }
            return Snapshot(generation: generation, validUntil: state.validUntil)
        }
    }
    /// Tightens this incarnation's qualification to a bounded writer lease deadline.
    @discardableResult
    public func bindLease(validUntil deadline: ContinuousClock.Instant) -> Bool {
        let now = ContinuousClock.now
        return state.withLock { state in
            guard !state.revoked, state.validUntil > now, deadline > now else {
                state.revoked = true
                return false
            }
            state.validUntil = min(state.validUntil, deadline)
            return true
        }
    }
    /// Monotonically extends a live lease deadline; never resurrects an expired or revoked qualification.
    @discardableResult
    public func renewLease(validUntil deadline: ContinuousClock.Instant) -> Bool {
        let now = ContinuousClock.now
        return state.withLock { state in
            guard !state.revoked, state.validUntil > now, deadline > now else {
                state.revoked = true
                return false
            }
            if deadline > state.validUntil {
                state.validUntil = deadline
            }
            return true
        }
    }
    public func revoke() {
        state.withLock { $0.revoked = true }
    }
}
