import Foundation
import SwiftProtobuf
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

struct ProtobufFrameCodecTests {
    @Test("device confirmation commands require protocol 47", arguments: [false, true])
    func deviceProgressVersionBoundary(recorded: Bool) throws {
        var envelope = IMEnvelope(); envelope.requestID = 1
        if recorded { envelope.deviceRoomProgressRecorded = .init() }
        else { envelope.deviceRoomProgressReport = .init() }
        for oldVersion: UInt8 in [1, 45, 46] {
            envelope.protocolVersion = UInt32(oldVersion)
            #expect(throws: ProtobufFrameCodecError.protocolVersionMismatch) {
                _ = try ProtobufFrameCodec.encode(envelope, frameVersion: oldVersion)
            }
            let frame = Frame(version: oldVersion,
                command: recorded ? .deviceRoomProgressRecorded : .deviceRoomProgressReport,
                requestID: 1, payload: try envelope.serializedData())
            #expect(throws: ProtobufFrameCodecError.protocolVersionMismatch) { _ = try ProtobufFrameCodec.decode(frame) }
        }
        envelope.protocolVersion = 47
        #expect(try ProtobufFrameCodec.decode(ProtobufFrameCodec.encode(envelope, frameVersion: 47)) == envelope)
    }
    @Test("generated protobuf envelope round-trips with matching header")
    func roundTrip() throws {
        var envelope = IMEnvelope()
        envelope.requestID = 7
        envelope.protocolVersion = IMProtocolVersion.current
        envelope.syncPull = .init()
        let frame = try ProtobufFrameCodec.encode(envelope, frameVersion: UInt8(IMProtocolVersion.current))
        #expect(try ProtobufFrameCodec.decode(frame) == envelope)
    }

    @Test("header command and request ID cannot disagree with the envelope")
    func rejectsMismatchedHeader() throws {
        var envelope = IMEnvelope()
        envelope.requestID = 8
        envelope.protocolVersion = 1
        envelope.syncPull = .init()
        let frame = try ProtobufFrameCodec.encode(envelope, frameVersion: 1)
        let wrongCommand = Frame(version: 1, command: .heartbeat, requestID: 8, payload: frame.payload)
        let wrongRequest = Frame(version: 1, command: .syncPull, requestID: 9, payload: frame.payload)
        #expect(throws: ProtobufFrameCodecError.headerCommandMismatch) { _ = try ProtobufFrameCodec.decode(wrongCommand) }
        #expect(throws: ProtobufFrameCodecError.requestIDMismatch) { _ = try ProtobufFrameCodec.decode(wrongRequest) }
    }

    @Test("client codec rejects unnegotiated frame flags before protobuf decoding")
    func rejectsFrameFlags() throws {
        var envelope = IMEnvelope()
        envelope.requestID = 10
        envelope.protocolVersion = 1
        envelope.syncPull = .init()
        let plain = try ProtobufFrameCodec.encode(envelope, frameVersion: 1)
        let compressed = Frame(
            version: plain.version,
            flags: [.compressed],
            command: plain.command,
            requestID: plain.requestID,
            payload: plain.payload
        )
        #expect(throws: ProtobufFrameCodecError.unsupportedCompression) {
            _ = try ProtobufFrameCodec.decode(compressed)
        }
        #expect(throws: ProtobufFrameCodecError.unsupportedFrameFlags) {
            _ = try ProtobufFrameCodec.encode(envelope, frameVersion: 1, flags: [.compressed])
        }
    }

    @Test("client codec decodes a negotiated independently compressed frame")
    func negotiatedCompressionRoundTrip() throws {
        var envelope = IMEnvelope()
        envelope.requestID = 12
        envelope.protocolVersion = IMProtocolVersion.current
        envelope.groupEventPage = .init()
        envelope.groupEventPage.roomID = testUUIDWireBytes("00000000-0000-4000-8000-000000000011")
        var event = IMGroupEvent()
        event.sourceEventID = testUUIDWireBytes("00000000-0000-0000-0000-000000000012")
        event.roomSequence = 1
        event.payload = try testRoomEventPayload([
            "event_type": "message.accepted",
            "room_id": "00000000-0000-4000-8000-000000000011",
            "message_id": "00000000-0000-4000-8000-000000000013",
            "room_sequence": 1,
            "sender_user_id": "00000000-0000-4000-8000-000000000014",
            "text": String(repeating: "b", count: 8_192),
        ])
        envelope.groupEventPage.events = [event]

        let frame = try ProtobufFrameCodec.encode(
            envelope,
            frameVersion: UInt8(IMProtocolVersion.current),
            compression: .zlib,
            compressionThresholdBytes: 1,
            maximumExpansionRatio: 1_024
        )
        #expect(frame.flags == [.compressed])
        #expect(try ProtobufFrameCodec.decode(
            frame,
            compression: .zlib,
            maximumExpansionRatio: 1_024
        ) == envelope)
        #expect(throws: ProtobufFrameCodecError.unsupportedCompression) {
            _ = try ProtobufFrameCodec.decode(frame)
        }
    }

    @Test("client restores v21 group-page request correlation from the frame header")
    func headerBoundRequestIDRoundTrip() throws {
        var envelope = IMEnvelope()
        envelope.requestID = 13
        envelope.protocolVersion = 21
        envelope.groupEventPage = .init()
        envelope.groupEventPage.roomID = testUUIDWireBytes("00000000-0000-4000-8000-000000000013")

        let frame = try ProtobufFrameCodec.encode(
            envelope,
            frameVersion: 21,
            bindRequestIDToHeader: true
        )
        #expect(frame.flags == [.headerBoundRequestID])
        #expect(try ProtobufFrameCodec.decode(frame) == envelope)

        let wrongCommand = Frame(
            version: frame.version,
            flags: frame.flags,
            command: .syncBatch,
            requestID: frame.requestID,
            payload: frame.payload
        )
        #expect(throws: ProtobufFrameCodecError.unsupportedFrameFlags) {
            _ = try ProtobufFrameCodec.decode(wrongCommand)
        }
    }

    @Test("client codec applies the explicit protobuf nesting limit")
    func rejectsExcessiveMessageNesting() throws {
        let frame = try nestedSyncBatchFrame()
        #expect(throws: ProtobufFrameCodecError.payloadDecodeFailed) {
            _ = try ProtobufFrameCodec.decode(frame, maximumMessageDepth: 1)
        }
        #expect(throws: ProtobufFrameCodecError.invalidMessageDepthLimit) {
            _ = try ProtobufFrameCodec.decode(frame, maximumMessageDepth: 0)
        }
        #expect(try ProtobufFrameCodec.decode(frame, maximumMessageDepth: 8).syncBatch.records.count == 1)
    }

    private func nestedSyncBatchFrame() throws -> Frame {
        var envelope = IMEnvelope()
        envelope.requestID = 11
        envelope.protocolVersion = 1
        envelope.syncBatch = .init()
        envelope.syncBatch.records = [.init()]
        return try ProtobufFrameCodec.encode(envelope, frameVersion: 1)
    }

    @Test("zero request ID is valid only for a state-free availability hint")
    func encodesAsyncAvailabilityHint() throws {
        var envelope = IMEnvelope()
        envelope.requestID = 0
        envelope.protocolVersion = 1
        envelope.syncAvailable = .init()
        envelope.syncAvailable.eventID = 7
        envelope.syncAvailable.highWatermark = 11
        let frame = try ProtobufFrameCodec.encode(envelope, frameVersion: 1)
        #expect(frame.command == .syncAvailable)
        #expect(try ProtobufFrameCodec.decode(frame) == envelope)
    }

    @Test("live activity frames preserve request correlation and server-push semantics")
    func roundTripsLiveActivityFrames() throws {
        var preference = IMEnvelope()
        preference.requestID = 17
        preference.protocolVersion = IMProtocolVersion.current
        preference.presencePublicationControl = .init()
        preference.presencePublicationControl.mode = .suppressed
        let preferenceFrame = try ProtobufFrameCodec.encode(preference, frameVersion: UInt8(IMProtocolVersion.current))
        #expect(preferenceFrame.command == .presencePublicationControl)
        #expect(try ProtobufFrameCodec.decode(preferenceFrame) == preference)

        var presence = IMEnvelope()
        presence.requestID = 0
        presence.protocolVersion = IMProtocolVersion.current
        presence.presenceChanged = .init()
        presence.presenceChanged.roomID = testUUIDWireBytes("00000000-0000-0000-0000-000000000018")
        presence.presenceChanged.targetUserID = testUUIDWireBytes("00000000-0000-0000-0000-000000000019")
        presence.presenceChanged.isOnline = true
        presence.presenceChanged.expiresAtMs = 1_750_000_000_000
        let presenceFrame = try ProtobufFrameCodec.encode(presence, frameVersion: UInt8(IMProtocolVersion.current))
        #expect(presenceFrame.command == .presenceChanged)
        #expect(try ProtobufFrameCodec.decode(presenceFrame) == presence)
    }
}
