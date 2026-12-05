import Foundation
import IMActorContracts
import IMActorRuntime
import IMCore
@testable import IMServerApplication
@testable import IMServerContracts
import Testing

@Suite("Message preparation failures do not imply an uncertain business write")
struct PreparedRoomSendFailureBoundaryTests {
    private struct TransportUnavailable: Error {}

    @Test("preparation failure releases the turn and lets the same room accept its successor")
    func preparationFailureKeepsRoomReady() async throws {
        let configuration = try RoomRuntimeConfiguration()
        let budget = RoomCommandBudget(configuration: configuration)
        let lane = RoomTurnLane<Int, Int>(
            token: .init(roomID: RoomID(uuid: UUID()), owner: try .init(shardID: "test", epoch: 0),
                activationEpoch: try .init(1),
                host: .init(hostID: ActorHostID(uuid: UUID()), incarnationID: UUID())),
            configuration: configuration, budget: budget, classify: { _ in .barrier },
            execute: { turn in
                do {
                    _ = try await executePreparedRoomSendOperationBatch {
                        if turn.items.first?.request == 0 { throw TransportUnavailable() }
                        return .init { [] }
                    }
                    return .committed(turn.items.map(\.request))
                } catch { return roomDomainCompletion(error) }
            },
            onUncertain: { _ in Issue.record("preparation failure must not retire the room") })
        await #expect(throws: RoomCallFailure.rolledBack(.unavailable)) {
            try await lane.submit(request: 0, deadline: .now + .seconds(5))
        }
        #expect(await lane.snapshot().phase == .ready)
        #expect(await lane.snapshot().unresolvedCount == 0)
        #expect(budget.snapshot().commandCount == 0)
        #expect(try await lane.submit(request: 1, deadline: .now + .seconds(5)) == 1)
        #expect(await lane.snapshot().phase == .ready)
        #expect(budget.snapshot().commandCount == 0)
    }

    @Test("transport failure before an execution capability exists is not accepted")
    func preparationTransportFailure() async throws {
        await #expect(throws: RoomCallFailure.notAccepted(.unavailable)) {
            _ = try await executePreparedRoomSendOperationBatch {
                throw TransportUnavailable()
            }
        }
    }

    @Test("cancelled preparation has no uncertain message write")
    func preparationCancellation() async throws {
        await #expect(throws: RoomCallFailure.notAccepted(.cancelled)) {
            _ = try await executePreparedRoomSendOperationBatch {
                throw CancellationError()
            }
        }
    }

    @Test("uncertainty from a preparation dependency is not message commit uncertainty")
    func preparationDependencyUncertainty() async throws {
        await #expect(throws: RoomCallFailure.notAccepted(.unavailable)) {
            _ = try await executePreparedRoomSendOperationBatch {
                throw RoomCallFailure.outcomeUnknown
            }
        }
    }

    @Test("a proven stale activation remains stale")
    func preparationAuthorityFailure() async throws {
        await #expect(throws: RoomCallFailure.notAccepted(.staleActivation)) {
            _ = try await executePreparedRoomSendOperationBatch {
                throw RoomCallFailure.notAccepted(.staleActivation)
            }
        }
    }

    @Test("uncertain execution retains the transaction recovery path")
    func executionUncertainty() async throws {
        await #expect(throws: RoomCallFailure.outcomeUnknown) {
            _ = try await executePreparedRoomSendOperationBatch {
                .init { throw RoomCallFailure.outcomeUnknown }
            }
        }
    }

    @Test("an unclassified error after execution begins remains unknown to the host")
    func executionTransportFailure() async throws {
        do {
            _ = try await executePreparedRoomSendOperationBatch {
                .init { throw TransportUnavailable() }
            }
            Issue.record("execution should have failed")
        } catch {
            let completion: RoomTransactionCompletion<[RoomMessagingResult]> = roomDomainCompletion(error)
            guard case .outcomeUnknown = completion else {
                Issue.record("an execution failure cannot be reclassified as pre-write rejection")
                return
            }
        }
    }
}
