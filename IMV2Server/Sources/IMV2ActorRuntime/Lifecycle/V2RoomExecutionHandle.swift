import Foundation
import IMV2ActorContracts
import Synchronization

/// The wire adapter decodes once. Local callers pass their model directly.
struct V2RoomInvocation<Request: Sendable>: Sendable {
    let byteCount: Int
    let request: Request
    init(_ request: Request) {
        self.request = request
        byteCount = V2ActorPayloadBudget.retainedBytes(of: request)
    }

}

/// Process drain closes every room's new admission before scanning any room.
final class V2RoomHostAdmission: Sendable {
    private let accepting = Atomic(false)
    var isAccepting: Bool { accepting.load(ordering: .acquiring) }
    func open() { accepting.store(true, ordering: .releasing) }
    func close() { accepting.store(false, ordering: .releasing) }
}

/// Local authority for one exact activation. Host lifecycle writes and room
/// execution reads share only this room's short synchronous critical section.
final class V2RoomExecutionAuthority: Sendable {
    private struct State {
        var phase: V2RoomActivationPhase = .restoring
        var inFlight = 0
    }
    private let state: Mutex<State>
    private let qualification: V2ActorServiceQualification
    private let admission: @Sendable () -> Bool
    private let generation: UUID
    private let hostAdmission: V2RoomHostAdmission?

    init(
        admission: @escaping @Sendable () -> Bool, qualification: V2ActorServiceQualification,
        generation: UUID, hostAdmission: V2RoomHostAdmission? = nil
    ) {
        state = Mutex(State())
        self.admission = admission
        self.qualification = qualification
        self.generation = generation
        self.hostAdmission = hostAdmission
    }
    func setPhase(_ phase: V2RoomActivationPhase) { state.withLock { $0.phase = phase } }
    var inFlight: Int { state.withLock { $0.inFlight } }
    var ready: Bool { state.withLock { $0.phase == .ready } }
    func deadline() -> ContinuousClock.Instant? {
        state.withLock { value in
            guard value.phase == .ready || value.phase == .draining,
                let proof = qualification.snapshot(), proof.generation == generation,
                .now < proof.validUntil, (value.phase == .draining || admission())
            else { return nil }
            return proof.validUntil
        }
    }
    func admit() throws {
        try state.withLock { value in
            guard hostAdmission?.isAccepting != false, value.phase == .ready else {
                throw V2RoomCallFailure.notAccepted(.retired)
            }
            guard let proof = qualification.snapshot(), proof.generation == generation,
                .now < proof.validUntil, (value.phase == .draining || admission())
            else { throw V2RoomCallFailure.notAccepted(.authorityLost) }
            value.inFlight += 1
        }
    }
    func finish() {
        state.withLock {
            precondition($0.inFlight > 0)
            $0.inFlight -= 1
        }
    }
}

/// Never decoded from RPC, never reused by a later activation of the room.
public final class V2RoomExecutionHandle<Request: Sendable, Response: Sendable>:
    Sendable
{
    var isReady: Bool { authority.ready }
    public let token: V2RoomActivationToken
    private let lane: V2RoomTurnLane<Request, Response>
    private let authority: V2RoomExecutionAuthority
    init(
        token: V2RoomActivationToken, lane: V2RoomTurnLane<Request, Response>,
        authority: V2RoomExecutionAuthority
    ) {
        self.token = token
        self.lane = lane
        self.authority = authority
    }
    public func invoke(request: Request, deadline: ContinuousClock.Instant) async throws -> Response {
        try await invoke(decodedInvocation: V2RoomInvocation(request), deadline: deadline)
    }
    /// Registration returns after admission. The completion owns the authority
    /// reference until the room has released or quarantined its physical work.
    package nonisolated(nonsending) func enqueueJoined(request: Request, deadline: ContinuousClock.Instant,
        completion: @escaping @Sendable (Result<Response, V2RoomCallFailure>) -> Void
    ) async throws -> (@Sendable () -> Void)? {
        guard !Task.isCancelled else { throw V2RoomCallFailure.notAccepted(.cancelled) }
        guard deadline > .now else { throw V2RoomCallFailure.notAccepted(.deadlineExceeded) }
        try authority.admit()
        V2SendPathTrace.current?.mark("host_invoke_enter")
        V2SendPathTrace.current?.mark("host_lane_dispatch")
        do {
            return try await lane.enqueueJoined(V2RoomInvocation(request), deadline: deadline) { [authority] result in
                authority.finish()
                completion(result)
            }
        } catch { authority.finish(); throw error }
    }
    nonisolated(nonsending) func invoke(decodedInvocation: V2RoomInvocation<Request>,
                deadline: ContinuousClock.Instant, joinDispatchedWork: Bool = false) async throws -> Response {
        try Task.checkCancellation()
        guard deadline > .now else { throw V2RoomCallFailure.notAccepted(.deadlineExceeded) }
        try authority.admit()
        defer { authority.finish() }
        V2SendPathTrace.current?.mark("host_invoke_enter")
        V2SendPathTrace.current?.mark("host_lane_dispatch")
        let result = try await lane.submit(decodedInvocation: decodedInvocation, deadline: deadline, joinDispatchedWork: joinDispatchedWork)
        V2SendPathTrace.current?.mark("host_lane_return")
        return result
    }
}
