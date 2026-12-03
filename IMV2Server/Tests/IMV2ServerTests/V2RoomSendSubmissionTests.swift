import Foundation
import IMV2Core
import IMV2ActorContracts
@testable import IMV2ServerApplication
@testable import IMV2ServerContracts
@testable import IMV2ServerInfrastructure
import Testing

@Suite struct V2RoomSendSubmissionTests {
    let room = RoomID(uuid: UUID())
    let sender = UserID(uuid: UUID())
    let id = ClientMessageID(uuid: UUID())

    private func command(_ text: String = "a", sender: UserID? = nil, deadline: UInt64 = 1_750_000_060_000) throws -> V2MessageSendOperationCommand {
        try .init(command: .init(roomID: room, senderUserID: sender ?? self.sender, clientMessageID: id,
                                 text: text, limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: deadline)
    }

    @Test func foldsOnlyEquivalentAttemptsAndRetainsEveryReplyPosition() async throws {
        let a = try command(), other = try command(sender: .init(uuid: UUID()))
        let changed = try command("changed"), later = try command(deadline: 1_750_000_061_000)
        let store = RecordingRoomSendPersistence()
        let token = V2RoomActivationToken(roomID: room, owner: try .init(shardID: "room", epoch: 1),
            activationEpoch: try .init(1), host: .init(hostID: .init(uuid: UUID()), incarnationID: UUID()))
        let executor = try V2RoomMessagingExecutor(token: token, persistence: store,
            limits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64)
        let submitted = [a, other, changed, later, a]
        let result = try await executor.executeSendOperationBatch([a, other, a, changed, changed, later, a])
        #expect(await store.commands == submitted)
        let expected = try submitted.enumerated().map { try RecordingRoomSendPersistence.result($0.element, ordinal: $0.offset) }
        #expect(result == [expected[0], expected[1], expected[0], expected[2], expected[2], expected[3], expected[4]])
    }

    @Test func retriesDoNotBypassAdmissionOrMemoizeAnUnknownCommit() async throws {
        let a = try command()
        let store = RecordingRoomSendPersistence()
        let token = V2RoomActivationToken(roomID: room, owner: try .init(shardID: "room", epoch: 1),
            activationEpoch: try .init(1), host: .init(hostID: .init(uuid: UUID()), incarnationID: UUID()))
        let executor = try V2RoomMessagingExecutor(token: token, persistence: store,
            limits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64)
        await #expect(throws: V2RoomCallFailure.notAccepted(.invalidRequest)) {
            try await executor.executeSendOperationBatch(Array(repeating: a, count: 257))
        }
        #expect(await store.commands.isEmpty)
        await store.failNextExecution()
        await #expect(throws: V2RoomCallFailure.outcomeUnknown) {
            try await executor.executeSendOperationBatch(Array(repeating: a, count: 128))
        }
        #expect(await store.commands == [a])
        let values = try await executor.executeSendOperationBatch([a, a])
        #expect(await store.executions == 2)
        #expect(values.count == 2 && values[0] == values[1])
    }

    @Test func roomHeadsAcceptInterleavingAndRejectGaps() throws {
        let roomA = UUID(), roomB = UUID(), fingerprint = try command().command.fingerprint
        func row(_ room: UUID, _ pos: Int64, _ timeline: Int64, revision: Int64 = 2) -> PlainRoomLogMessageInput {
            .init(ordinal: 0, roomID: room, messageID: UUID(), eventID: UUID(), senderID: UUID(), clientMessageID: UUID(),
                  persistsRoomAdmission: false, roomSequence: pos, timelineSequence: timeline, commandWindowUsed: 0,
                  text: "a", entities: [], replyToMessageID: nil, forwardedFromMessageID: nil, forwardedFromUserID: nil,
                  membershipRevision: revision, fingerprint: fingerprint, createdAtPostgresMicroseconds: 1)
        }
        let heads = try PlainDirectRoomLogBatchWritePath.roomHeads([row(roomA, 130, 3), row(roomB, 21, 1), row(roomA, 131, 4)])
        #expect(heads.count == 2)
        #expect(heads[roomA]?.previousRoom == 129 && heads[roomA]?.previousTimeline == 2 && heads[roomA]?.lastIndex == 2)
        #expect(heads[roomB]?.previousRoom == 20 && heads[roomB]?.previousTimeline == 0 && heads[roomB]?.lastIndex == 1)
        for bad in [row(roomA, 132, 4), row(roomA, 131, 5), row(roomA, 130, 3), row(roomA, 131, 4, revision: 3)] {
            #expect(throws: V2RoomWriteStoreError.corruptPersistenceState) {
                try PlainDirectRoomLogBatchWritePath.roomHeads([row(roomA, 130, 3), bad])
            }
        }
    }
}

private actor RecordingRoomSendPersistence: V2RoomMessagingPersisting {
    private(set) var commands: [V2MessageSendOperationCommand] = []
    private(set) var executions = 0
    private var fail = false
    func failNextExecution() { fail = true }
    private func begin() throws {
        executions += 1
        if fail { fail = false; throw V2RoomCallFailure.outcomeUnknown }
    }
    func execute(_ command: V2RoomMessagingCommand) async throws -> V2RoomMessagingResult {
        throw V2RoomCallFailure.notAccepted(.invalidRequest)
    }
    func prepareSendOperationBatch(_ commands: [V2MessageSendOperationCommand],
                                   deadline: ContinuousClock.Instant?) async throws -> V2PreparedRoomSendOperationBatch {
        self.commands = commands
        return .init {
            try await self.begin()
            return try commands.enumerated().map { try Self.result($0.element, ordinal: $0.offset) }
        }
    }
    static func result(_ command: V2MessageSendOperationCommand, ordinal: Int) throws -> V2RoomMessagingResult {
        .sendOperation(.receipt(try .init(identity: command.identity, fingerprint: command.fingerprint,
            outcome: .rejected(.invalidContent), resolvedAtMilliseconds: UInt64(ordinal + 1))))
    }
}
