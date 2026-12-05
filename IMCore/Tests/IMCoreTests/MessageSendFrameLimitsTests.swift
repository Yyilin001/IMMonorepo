import Foundation
import Testing
@testable import IMCore

struct MessageSendFrameLimitsTests {
    @Test func v45SendCanUseBoundedLargeFrameWhileOrdinaryFrameStaysSmall() throws {
        let limits = try FrameLimits(maximumPayloadBytes: 64, maximumMessageSendPayloadBytes: 1_024, acceptedVersions: [45])
        let send = Frame(version: 45, command: .messageSendOperation, requestID: 1, payload: Data(repeating: 7, count: 512))
        let encoded = try FrameCodec.encode(send, limits: limits)
        #expect(try FrameCodec.decodeExactlyOne(encoded, limits: limits) == send)
        let ordinary = Frame(version: 45, command: .syncPull, requestID: 2, payload: Data(repeating: 7, count: 512))
        #expect(throws: FrameCodecError.payloadTooLarge(512)) { _ = try FrameCodec.encode(ordinary, limits: limits) }
        var decoder = FrameDecoder(limits: limits)
        var ordinaryHeader = encoded
        ordinaryHeader[4] = 0
        ordinaryHeader[5] = 30
        #expect(throws: FrameCodecError.declaredPayloadTooLarge(512)) { _ = try decoder.append(Data(ordinaryHeader.prefix(Frame.headerLength))) }
    }

    @Test func unsupportedOldVersionIsRejected() throws {
        let limits = try FrameLimits(maximumPayloadBytes: 64, acceptedVersions: [45])
        let frame = Frame(version: 44, command: .messageSendOperationRecover, requestID: 1, payload: Data())
        #expect(throws: FrameCodecError.unsupportedVersion(44)) { _ = try FrameCodec.encode(frame, limits: limits) }
        let valid = try FrameCodec.encode(.init(version: 45, command: .messageSendOperationRecover, requestID: 1, payload: Data()), limits: limits)
        var oldHeader = valid
        oldHeader[2] = 44
        var decoder = FrameDecoder(limits: limits)
        #expect(throws: FrameCodecError.unsupportedVersion(44)) { _ = try decoder.append(Data(oldHeader.prefix(Frame.headerLength))) }
    }

    @Test func existingLargeOrdinaryLimitInitializerRemainsValid() throws {
        let limits = try FrameLimits(maximumPayloadBytes: 2_000_000, acceptedVersions: [44])
        #expect(limits.maximumPayloadBytes == 2_000_000)
    }
}
