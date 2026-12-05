import Foundation
import IMActorContracts
import IMServerApplication
import IMServerContracts
@testable import IMServerInfrastructure

// Test orchestration only: each handle has its own transaction and failure.
// This deliberately offers no production cross-room batching entry point.
extension PostgresMessageSendOperationStore {
    func executeIndependentRoomTurns(_ turns: [PreparedMessageSendBatch],
        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
        now: @escaping @Sendable () -> Date
    ) async throws -> [Result<[RoomMessagingResult], any Error>] {
        let rooms = Dictionary(grouping: turns.enumerated().map { ($0.offset, $0.element) },
            by: { $0.1.activationToken.roomID })
        return await withTaskGroup(of: [(Int, Result<[RoomMessagingResult], any Error>)].self) { group in
            for roomTurns in rooms.values {
                group.addTask {
                    var values: [(Int, Result<[RoomMessagingResult], any Error>)] = []
                    for (index, turn) in roomTurns {
                        do { values.append((index, .success(try await self.executePreparedRoomSend(turn,
                            capacityProfile: capacityProfile, identifiers: identifiers, now: now)))) }
                        catch { values.append((index, .failure(error))) }
                    }
                    return values
                }
            }
            var results: [(Int, Result<[RoomMessagingResult], any Error>)] = []
            for await values in group { results += values }
            return results.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    func executeIndependentRoomTurnsPreborrowing(_ turns: [PreparedMessageSendBatch],
        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
        now: @escaping @Sendable () -> Date, control: OwnerBatchBorrowControl
    ) async throws -> [Result<[RoomMessagingResult], any Error>] {
        let rooms = Dictionary(grouping: turns.enumerated().map { ($0.offset, $0.element) },
            by: { $0.1.activationToken.roomID })
        return await withTaskGroup(of: [(Int, Result<[RoomMessagingResult], any Error>)].self) { group in
            for roomTurns in rooms.values {
                group.addTask {
                    var values: [(Int, Result<[RoomMessagingResult], any Error>)] = []
                    for (index, turn) in roomTurns {
                        do { values.append((index, .success(try await self.executePreparedRoomSendPreborrowing(turn,
                            capacityProfile: capacityProfile, identifiers: identifiers, now: now, control: control)))) }
                        catch { values.append((index, .failure(error))) }
                    }
                    return values
                }
            }
            var results: [(Int, Result<[RoomMessagingResult], any Error>)] = []
            for await values in group { results += values }
            return results.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }
}
