import IMActorContracts
import IMCore

public enum RoomClientPrincipal: Sendable {
    case user(UserID)
    case service
}

/// Client of the configured Core. There is deliberately no per-room state.
public struct RoomCoreCommands: Sendable {
    public typealias Call = @Sendable (RoomRequest, RoomClientPrincipal, ContinuousClock.Instant) async throws -> RoomResponse
    public typealias Read = @Sendable ([ActorRoomRecoveryItemQuery], ContinuousClock.Instant) async throws -> [RoomRecoveryQueryOutcome]
    private let submit: Call
    private let read: Read
    public init(call: @escaping Call, read: @escaping Read) { self.submit = call; self.read = read }

    public func call(_ request: RoomRequest, principal: RoomClientPrincipal, deadline: ContinuousClock.Instant) async throws -> RoomResponse {
        guard request.roomID.uuidValue != nil else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        guard !Task.isCancelled, deadline > .now else {
            throw RoomCallFailure.notAccepted(Task.isCancelled ? .cancelled : .deadlineExceeded)
        }
        return try await submit(request, principal, deadline)
    }

    public func recoveryStates(_ queries: [ActorRoomRecoveryItemQuery], deadline: ContinuousClock.Instant,
                               onSettled: @escaping @Sendable ([RoomRecoveryQueryOutcome]) async -> Void) async throws -> [RoomRecoveryQueryOutcome] {
        struct Pair: Hashable { let room: RoomID; let viewer: UserID }
        guard queries.count <= 128, queries.allSatisfy({ $0.kind == .state && $0.roomID.uuidValue != nil && $0.actorUserID.uuidValue != nil }),
              Set(queries.map { Pair(room: $0.roomID, viewer: $0.actorUserID) }).count == queries.count else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        return await withTaskGroup(of: (Int, [RoomRecoveryQueryOutcome]).self) { group in
            for start in stride(from: 0, to: queries.count, by: 32) {
                let part = Array(queries[start..<min(start + 32, queries.count)])
                group.addTask {
                    do {
                        let values = try await read(part, deadline)
                        guard values.map(\.query) == part else { throw RoomCallFailure.outcomeUnknown }
                        return (start, values)
                    } catch {
                        let failure = error as? RoomCallFailure ?? .outcomeUnknown
                        return (start, part.map { .init(query: $0, result: .failure(failure)) })
                    }
                }
            }
            var chunks = [(Int, [RoomRecoveryQueryOutcome])]()
            for await chunk in group { await onSettled(chunk.1); chunks.append(chunk) }
            return chunks.sorted { $0.0 < $1.0 }.flatMap { $0.1 }
        }
    }
}
