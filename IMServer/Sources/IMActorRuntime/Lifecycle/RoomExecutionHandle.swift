import Foundation
import IMActorContracts
import Synchronization

/// The wire adapter decodes once. Local callers pass their model directly.
struct RoomInvocation<Request: Sendable>: Sendable {
    let byteCount: Int
    let request: Request
    init(_ request: Request) {
        self.request = request
        byteCount = ActorPayloadBudget.retainedBytes(of: request)
    }

}

/// Process drain closes every room's new admission before scanning any room.
final class RoomHostAdmission: Sendable {
    private let accepting = Atomic(false)
    var isAccepting: Bool { accepting.load(ordering: .acquiring) }
    func open() { accepting.store(true, ordering: .releasing) }
    func close() { accepting.store(false, ordering: .releasing) }
}

/// Local authority for one exact activation. Host lifecycle writes and room
/// execution reads share only this room's short synchronous critical section.
final class RoomExecutionAuthority: Sendable {
    private struct State {
        var phase: RoomActivationPhase = .restoring
        var inFlight = 0
    }
    private let state: Mutex<State>
    private let qualification: ActorServiceQualification
    private let admission: @Sendable () -> Bool
    private let generation: UUID
    private let hostAdmission: RoomHostAdmission?

    init(
        admission: @escaping @Sendable () -> Bool, qualification: ActorServiceQualification,
        generation: UUID, hostAdmission: RoomHostAdmission? = nil
    ) {
        state = Mutex(State())
        self.admission = admission
        self.qualification = qualification
        self.generation = generation
        self.hostAdmission = hostAdmission
    }
    func setPhase(_ phase: RoomActivationPhase) { state.withLock { $0.phase = phase } }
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
                throw RoomCallFailure.notAccepted(.retired)
            }
            guard let proof = qualification.snapshot(), proof.generation == generation,
                .now < proof.validUntil, (value.phase == .draining || admission())
            else { throw RoomCallFailure.notAccepted(.authorityLost) }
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
public final class RoomExecutionHandle<Request: Sendable, Response: Sendable>:
    Sendable
{
    var readyToken: RoomActivationToken? { authority.ready ? token : nil }
    public let token: RoomActivationToken
    private let lane: RoomTurnLane<Request, Response>
    private let authority: RoomExecutionAuthority
    init(
        token: RoomActivationToken, lane: RoomTurnLane<Request, Response>,
        authority: RoomExecutionAuthority
    ) {
        self.token = token
        self.lane = lane
        self.authority = authority
    }
    public func invoke(request: Request, deadline: ContinuousClock.Instant) async throws -> Response {
        try await invoke(decodedInvocation: RoomInvocation(request), deadline: deadline)
    }
    func invoke(decodedInvocation: RoomInvocation<Request>,
                deadline: ContinuousClock.Instant, joinDispatchedWork: Bool = false) async throws -> Response {
        try Task.checkCancellation()
        guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        try authority.admit()
        defer { authority.finish() }
        SendPathTrace.current?.mark("host_invoke_enter")
        SendPathTrace.current?.mark("host_lane_dispatch")
        let result = try await lane.submit(decodedInvocation: decodedInvocation, deadline: deadline, joinDispatchedWork: joinDispatchedWork)
        SendPathTrace.current?.mark("host_lane_return")
        return result
    }
}
