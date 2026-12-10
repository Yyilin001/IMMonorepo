@testable import IMServerContracts
import Foundation
import IMCore
import IMRealtimeProtocol
@testable import IMServerInfrastructure
import SwiftProtobuf
import Testing
@testable import IMServerGateway

struct ProtobufFrameCodecTests {
    @Test("business frames accept only the current protocol", arguments: ["sync", "progress", "progressRecorded"])
    func businessProtocolBoundary(command: String) throws {
        var envelope = IMEnvelope(); envelope.requestID = 1
        let frameCommand: FrameCommand
        switch command {
        case "sync": envelope.syncPull = .init(); frameCommand = .syncPull
        case "progress": envelope.deviceRoomProgressReport = .init(); frameCommand = .deviceRoomProgressReport
        default: envelope.deviceRoomProgressRecorded = .init(); frameCommand = .deviceRoomProgressRecorded
        }
        let current = UInt8(IMProtocolVersion.current)
        for unsupported in Array(UInt8(0)..<current) + [current + 1] {
            envelope.protocolVersion = UInt32(unsupported)
            #expect(throws: ServerProtobufFrameCodecError.protocolVersionMismatch) {
                _ = try ServerProtobufFrameCodec.encode(envelope, frameVersion: unsupported)
            }
            let frame = Frame(version: unsupported, command: frameCommand,
                requestID: 1, payload: try envelope.serializedData())
            #expect(throws: ServerProtobufFrameCodecError.protocolVersionMismatch) {
                _ = try ServerProtobufFrameCodec.decode(frame)
            }
        }
        envelope.protocolVersion = IMProtocolVersion.current
        #expect(try ServerProtobufFrameCodec.decode(ServerProtobufFrameCodec.encode(envelope, frameVersion: current)) == envelope)
    }
    @Test("heartbeat progress and authoritative scope state survive protobuf framing")
    func heartbeatProgressRoundTrip() throws {
        let room = UUID().wireBytes
        var progress = IMGroupEventProgress(); progress.roomID = room
        progress.scopeGeneration = 7; progress.appliedRoomSequence = 12
        var request = IMEnvelope(); request.requestID = 3
        request.protocolVersion = IMProtocolVersion.current; request.heartbeat.roomProgress = [progress]
        let decoded = try ServerProtobufFrameCodec.decode(ServerProtobufFrameCodec.encode(request,
            frameVersion: UInt8(IMProtocolVersion.current)))
        #expect(decoded.heartbeat.roomProgress == [progress])
        var state = IMGroupEventProgressState(); state.roomID = room; state.scopeGeneration = 7
        state.highWatermark = 15; state.appliedRoomSequence = 12; state.ready = false
        var response = IMEnvelope(); response.requestID = 3
        response.protocolVersion = IMProtocolVersion.current
        response.heartbeatAck.serverTimeMs = 123; response.heartbeatAck.roomSubscriptionStates = [state]
        let ack = try ServerProtobufFrameCodec.decode(ServerProtobufFrameCodec.encode(response,
            frameVersion: UInt8(IMProtocolVersion.current)))
        #expect(ack.heartbeatAck.roomSubscriptionStates == [state])
        #expect(!ack.heartbeatAck.roomSubscriptionStates[0].ready)
    }

    @Test("recipient-specific author TCP payload retains private alias and its original revision")
    func authorContactAliasRoundTrip() throws {
        let actor = UserID(uuid:UUID()),target = UserID(uuid:UUID()),device = DeviceID(uuid:UUID()),room = RoomID(uuid:UUID()),now = Date()
        let revision = try #require(ProfileRevision(rawValue:1))
        let view = try ProfileView(userID:target,publicIdentity:.init(userID:target,handle:.init("aliaswire"),displayName:"Public",accountKind:.regular),avatar:nil,state:.active,revision:revision,visibilityRevision:revision)
        let lease = try PresentationAccessLease(actorUserID:actor,deviceID:device,key:.init(userID:target,context:.room(room)),profileRevision:revision,visibilityRevision:revision,contextRevision:1,observedAt:now,validUntil:now.addingTimeInterval(120))
        let alias = try ContactAlias(ownerUserID:actor,targetUserID:target,remarkName:"Private name",revision:#require(.init(rawValue:9)))
        let presentation = try AuthorizedProfilePresentation(view:view,lease:lease,contactAlias:alias)
        let batch = try ProfilePresentationBatchResponse(serverNowUnixMilliseconds:lease.observedAtUnixMilliseconds,results:[.presentation(presentation,avatar:nil)])
        let delta = try AuthorPresentationDelta(streamID:UUID(),viewID:UUID(),sequence:1,actorUserID:actor,deviceID:device,roomID:room,batch:batch)
        var envelope = IMEnvelope();envelope.protocolVersion = IMProtocolVersion.current
        envelope.authorPresentationDelta = try AuthorPresentationWireCodec.encode(delta: delta)
        let decoded = try ServerProtobufFrameCodec.decode(ServerProtobufFrameCodec.encode(envelope,frameVersion:UInt8(IMProtocolVersion.current)))
        #expect(try AuthorPresentationWireCodec.decode(delta: decoded.authorPresentationDelta) == delta)
    }

    @Test("sync record byte budgeting matches the protobuf repeated field")
    func sizesSyncBatchRecordExactly() throws {
        let personal = TestWirePayloads.personalDirectRoomProfile(
            displayName: String(repeating: "x", count: 700)
        )
        let payloadData = try personal.serializedDeterministicData()
        let record = try SyncRecord(
            sequence: 16_384,
            sourceEventID: try .init("00000000-0000-0000-0000-000000000123"),
            projectionKind: "direct_room_profile",
            payload: payloadData
        )
        var protobuf = IMSyncRecord()
        protobuf.userSyncSequence = record.sequence
        protobuf.sourceEventID = try record.sourceEventID.requireWireBytes()
        protobuf.payload = personal
        let encodedRecordBytes = try protobuf.serializedData().count
        let repeatedFieldBytes = 1 + protobufVarintBytes(encodedRecordBytes) + encodedRecordBytes

        #expect(encodedSyncBatchRecordFieldBytes(record) == repeatedFieldBytes)
    }

    @Test("server protobuf codec rejects a mismatched command header")
    func rejectsMismatch() throws {
        var envelope = IMEnvelope()
        envelope.requestID = 11
        envelope.protocolVersion = IMProtocolVersion.current
        envelope.syncAck = .init()
        let frame = try ServerProtobufFrameCodec.encode(envelope, frameVersion: UInt8(IMProtocolVersion.current))
        let mismatch = Frame(version: UInt8(IMProtocolVersion.current), command: .syncPull, requestID: 11, payload: frame.payload)
        #expect(throws: ServerProtobufFrameCodecError.headerCommandMismatch) { _ = try ServerProtobufFrameCodec.decode(mismatch) }
    }

    @Test("server codec rejects unnegotiated frame flags before protobuf decoding")
    func rejectsFrameFlags() throws {
        var envelope = IMEnvelope()
        envelope.requestID = 12
        envelope.protocolVersion = IMProtocolVersion.current
        envelope.syncPull = .init()
        let plain = try ServerProtobufFrameCodec.encode(envelope, frameVersion: UInt8(IMProtocolVersion.current))
        let compressed = Frame(
            version: plain.version,
            flags: [.compressed],
            command: plain.command,
            requestID: plain.requestID,
            payload: plain.payload
        )
        #expect(throws: ServerProtobufFrameCodecError.unsupportedCompression) {
            _ = try ServerProtobufFrameCodec.decode(compressed)
        }
        #expect(throws: ServerProtobufFrameCodecError.unsupportedFrameFlags) {
            _ = try ServerProtobufFrameCodec.encode(envelope, frameVersion: UInt8(IMProtocolVersion.current), flags: [.compressed])
        }
    }

    @Test("server codec compresses only after negotiation and preserves envelope validation")
    func negotiatedCompressionRoundTrip() throws {
        let roomUUID = UUID()
        var envelope = IMEnvelope()
        envelope.requestID = 14
        envelope.protocolVersion = IMProtocolVersion.current
        envelope.groupEventPage = .init()
        envelope.groupEventPage.roomID = roomUUID.wireBytes
        var event = IMGroupEvent()
        event.sourceEventID = UUID(uuidString: "00000000-0000-0000-0000-000000000014")!.wireBytes
        event.roomSequence = 1
        event.payload = TestWirePayloads.roomAccepted(
            roomID: roomUUID,
            text: String(repeating: "a", count: 8_192)
        )
        envelope.groupEventPage.events = [event]

        let frame = try ServerProtobufFrameCodec.encode(
            envelope,
            frameVersion: UInt8(IMProtocolVersion.current),
            compression: .zlib,
            compressionThresholdBytes: 1,
            maximumExpansionRatio: 1_024
        )
        #expect(frame.flags == [.compressed])
        #expect(frame.payload.count < 512)
        #expect(try ServerProtobufFrameCodec.decode(
            frame,
            compression: .zlib,
            maximumExpansionRatio: 1_024
        ) == envelope)
        #expect(throws: ServerProtobufFrameCodecError.unsupportedCompression) {
            _ = try ServerProtobufFrameCodec.decode(frame)
        }
    }

    @Test("current group pages may bind request correlation to the frame header")
    func headerBoundRequestIDRoundTrip() throws {
        var envelope = IMEnvelope()
        envelope.requestID = 77
        envelope.protocolVersion = IMProtocolVersion.current
        envelope.groupEventPage = .init()
        envelope.groupEventPage.roomID = UUID().wireBytes

        let frame = try ServerProtobufFrameCodec.encode(
            envelope,
            frameVersion: UInt8(IMProtocolVersion.current),
            bindRequestIDToHeader: true
        )
        #expect(frame.flags == [.headerBoundRequestID])
        #expect(frame.requestID == 77)
        #expect(try IMEnvelope(serializedBytes: frame.payload).requestID == 0)
        #expect(try ServerProtobufFrameCodec.decode(frame) == envelope)
    }

    @Test("header-bound correlation is restricted to group-event pages")
    func rejectsInvalidHeaderBoundRequestIDUse() throws {
        var ordinary = IMEnvelope()
        ordinary.requestID = 78
        ordinary.protocolVersion = IMProtocolVersion.current
        ordinary.syncAck = .init()
        #expect(throws: ServerProtobufFrameCodecError.unsupportedFrameFlags) {
            _ = try ServerProtobufFrameCodec.encode(
                ordinary,
                frameVersion: UInt8(IMProtocolVersion.current),
                bindRequestIDToHeader: true
            )
        }

        var page = IMEnvelope()
        page.requestID = 79
        page.protocolVersion = 20
        page.groupEventPage = .init()
        #expect(throws: ServerProtobufFrameCodecError.protocolVersionMismatch) {
            _ = try ServerProtobufFrameCodec.encode(
                page,
                frameVersion: 20,
                bindRequestIDToHeader: true
            )
        }
    }

    @Test("server codec applies the explicit protobuf nesting limit")
    func rejectsExcessiveMessageNesting() throws {
        let frame = try nestedSyncBatchFrame()
        #expect(throws: ServerProtobufFrameCodecError.payloadDecodeFailed) {
            _ = try ServerProtobufFrameCodec.decode(frame, maximumMessageDepth: 1)
        }
        #expect(throws: ServerProtobufFrameCodecError.invalidMessageDepthLimit) {
            _ = try ServerProtobufFrameCodec.decode(frame, maximumMessageDepth: 0)
        }
        #expect(try ServerProtobufFrameCodec.decode(frame, maximumMessageDepth: 8).syncBatch.records.count == 1)
    }

    private func nestedSyncBatchFrame() throws -> Frame {
        var envelope = IMEnvelope()
        envelope.requestID = 13
        envelope.protocolVersion = IMProtocolVersion.current
        envelope.syncBatch = .init()
        envelope.syncBatch.records = [.init()]
        return try ServerProtobufFrameCodec.encode(envelope, frameVersion: UInt8(IMProtocolVersion.current))
    }
}

private func protobufVarintBytes(_ value: Int) -> Int {
    var remaining = value
    var count = 1
    while remaining >= 0x80 {
        remaining >>= 7
        count += 1
    }
    return count
}
