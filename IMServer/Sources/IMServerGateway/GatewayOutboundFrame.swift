import Foundation
import IMCore
import NIOCore
import NIOFoundationCompat
import SwiftProtobuf

/// Protobuf owns a contiguous NIO allocation with room for the wire header.
/// The protocol's repeating initializer really initializes every requested byte.
struct ProtobufOutputBytes: SwiftProtobufContiguousBytes {
    var buffer: ByteBuffer
    var count: Int { buffer.readableBytes - Frame.headerLength }
    init(repeating: UInt8, count: Int) {
        buffer = ByteBufferAllocator().buffer(capacity: Frame.headerLength + count)
        buffer.writeRepeatingByte(0, count: Frame.headerLength)
        buffer.writeRepeatingByte(repeating, count: count)
    }
    init<S: Sequence>(_ sequence: S) where S.Element == UInt8 {
        buffer = ByteBufferAllocator().buffer(capacity: Frame.headerLength + sequence.underestimatedCount)
        buffer.writeRepeatingByte(0, count: Frame.headerLength)
        buffer.writeBytes(sequence)
    }
    consuming func takeBuffer() -> ByteBuffer { buffer }
    func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try buffer.withUnsafeReadableBytes { try body(UnsafeRawBufferPointer(rebasing: $0.dropFirst(Frame.headerLength))) }
    }
    mutating func withUnsafeMutableBytes<R>(_ body: (UnsafeMutableRawBufferPointer) throws -> R) rethrows -> R {
        try buffer.withUnsafeMutableReadableBytes { try body(UnsafeMutableRawBufferPointer(rebasing: $0.dropFirst(Frame.headerLength))) }
    }
}

/// Immutable owned bytes can cross task boundaries and be shared for fanout.
/// Data conversion is confined to the public Data-based transport boundary.
struct GatewayOutboundFrame: Sendable {
    #if VolatileSendBenchmark
    var benchmarkSendAccepted = false
    #endif
    var sendTicket: GatewaySendTicket?
    var heartbeatProbe: GatewayHeartbeatProbe?
    let header: Frame
    let buffer: ByteBuffer
    var payloadCount: Int { buffer.readableBytes - Frame.headerLength }
    init(header: Frame, payload: consuming ProtobufOutputBytes) {
        self.header = header
        var owned = payload.takeBuffer()
        owned.setInteger(Frame.magic, at: 0, endianness: .big)
        owned.setInteger(header.version, at: 2)
        owned.setInteger(header.flags.rawValue, at: 3)
        owned.setInteger(header.command.rawValue, at: 4, endianness: .big)
        owned.setInteger(header.requestID, at: 6, endianness: .big)
        owned.setInteger(UInt32(owned.readableBytes - Frame.headerLength), at: 14, endianness: .big)
        buffer = consume owned
    }
    init(_ frame: Frame) {
        self.init(header: .init(version: frame.version, flags: frame.flags, command: frame.command,
            requestID: frame.requestID, payload: Data()), payload: ProtobufOutputBytes(frame.payload))
    }
    var dataFrame: Frame {
        .init(version: header.version, flags: header.flags, command: header.command, requestID: header.requestID,
            payload: buffer.getData(at: buffer.readerIndex + Frame.headerLength, length: payloadCount)!)
    }
    func validate(limits: FrameLimits) throws {
        try FrameCodec.validateForEncoding(header, limits: limits)
        guard payloadCount <= limits.maximumPayloadBytes(for: header.command, version: header.version) else {
            throw FrameCodecError.payloadTooLarge(payloadCount)
        }
    }
}
