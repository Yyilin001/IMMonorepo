@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServerInfrastructure

/// Test fixture only. Production acceptance uses the PostgreSQL store below;
/// keeping this implementation actor-isolated makes service tests deterministic
/// without pretending that in-memory state is a durable backend.
actor InMemoryRoomWriteStore: RoomWriteStore {
    private var rooms: [RoomID: RoomCommandState]
    private var shardStates: [RoomID: ShardAdmissionState]
    private var capacityProfileIDs: [RoomID: String]
    private let authorizedActors: Set<UserID>
    private let mediaPresentationResolver: @Sendable ([MediaReference]) throws -> [MediaPresentation]

    init(
        seed: [(RoomCommandState, ShardAdmissionState)],
        authorizedActors: Set<UserID>,
        capacityProfileID: String = "standard",
        mediaPresentationResolver: @escaping @Sendable ([MediaReference]) throws -> [MediaPresentation] = { media in
            guard media.isEmpty else { throw RoomWriteStoreError.corruptPersistenceState }
            return []
        }
    ) {
        self.rooms = Dictionary(uniqueKeysWithValues: seed.map { ($0.0.roomID, $0.0) })
        self.shardStates = Dictionary(uniqueKeysWithValues: seed.map { ($0.0.roomID, $0.1) })
        self.capacityProfileIDs = Dictionary(uniqueKeysWithValues: seed.map { ($0.0.roomID, capacityProfileID) })
        self.authorizedActors = authorizedActors
        self.mediaPresentationResolver = mediaPresentationResolver
    }

    func accept(
        command: SendMessageCommand,
        capacityProfile: CapacityProfile,
        identifiers: AcceptanceIdentifiers,
        now: Date
    ) throws -> SendMessageOutcome {
        guard let room = rooms[command.roomID], let shard = shardStates[command.roomID] else {
            throw RoomWriteStoreError.roomNotFound
        }
        guard capacityProfileIDs[command.roomID] == capacityProfile.id else {
            throw RoomWriteStoreError.capacityProfileMismatch
        }
        let dedupe = CommandDeduplicationKey(roomID: command.roomID, senderUserID: command.senderUserID, clientMessageID: command.clientMessageID)
        if room.acceptedCommands[dedupe] != nil {
            return try reduce(command: command, room: room, shard: shard, capacityProfile: capacityProfile, identifiers: identifiers, now: now)
        }
        guard authorizedActors.contains(command.senderUserID) else {
            throw RoomWriteStoreError.actorNotEligible
        }
        return try reduce(command: command, room: room, shard: shard, capacityProfile: capacityProfile, identifiers: identifiers, now: now)
    }

    private func reduce(
        command: SendMessageCommand,
        room: RoomCommandState,
        shard: ShardAdmissionState,
        capacityProfile: CapacityProfile,
        identifiers: AcceptanceIdentifiers,
        now: Date
    ) throws -> SendMessageOutcome {
        let result = try SendMessageReducer.reduce(
            command: command,
            roomState: room,
            shardState: shard,
            profile: capacityProfile.limits,
            identifiers: identifiers,
            now: now
        )
        switch result {
        case .accepted(let transaction):
            let accepted = transaction.acceptedMessage.materialized(
                mediaPresentations: try mediaPresentationResolver(transaction.acceptedMessage.media)
            )
            rooms[command.roomID] = transaction.nextRoomState
            shardStates[command.roomID] = transaction.nextShardState
            return .accepted(accepted)
        case .idempotent(let message):
            return .idempotent(message.materialized(
                mediaPresentations: try mediaPresentationResolver(message.media)
            ).receipt)
        case .idempotencyConflict:
            return .idempotencyConflict
        case .rateLimited(let seconds):
            return .rateLimited(retryAfterSeconds: seconds)
        case .unavailable(let reason):
            return .unavailable(reason)
        }
    }

    func state(for roomID: RoomID) -> (RoomCommandState, ShardAdmissionState)? {
        guard let room = rooms[roomID], let shard = shardStates[roomID] else { return nil }
        return (room, shard)
    }
}
