import IMServerApplication
import IMServerContracts
import Foundation
import IMCompression
import IMCore
import NIOCore
import SwiftProtobuf

/// 服务器帧与 protobuf 适配层的格式、资源预算和压缩错误。
public enum ServerProtobufFrameCodecError: Error, Equatable, Sendable {
    /// protobuf 反序列化失败，包括超过配置的消息深度。
    case payloadDecodeFailed
    /// envelope 没有可映射为帧命令的消息体。
    case missingEnvelopeBody
    /// 帧头命令与 protobuf 消息体类型不一致。
    case headerCommandMismatch
    /// 帧头与载荷请求号不一致，或帧头绑定模式下载荷请求号不为零。
    case requestIDMismatch
    /// 帧版本与载荷版本不一致，或零版本帧不是客户端握手。
    case protocolVersionMismatch
    /// 包含未知标志、编码调用直接指定标志，或请求号绑定用于不支持的版本或命令。
    case unsupportedFrameFlags
    /// 收到压缩帧但当前连接没有协商压缩。
    case unsupportedCompression
    /// 未压缩载荷超过预算。
    case uncompressedPayloadTooLarge
    /// 压缩失败，或编码使用的大小、阈值及扩展比配置无效。
    case compressionFailed
    /// 解压失败，包括解压预算、扩展比或压缩内容不满足要求。
    case decompressionFailed
    /// 解码深度上限不是正数。
    case invalidMessageDepthLimit
}

/// 服务器的纯帧与 protobuf 适配器。
///
/// 负责载荷编解码、帧头一致性、解压预算及协商标志，不执行 TLS 读写、连接认证或业务授权。
/// 完整字节流的帧长度与缓冲管理由外层帧解码器负责。
public enum ServerProtobufFrameCodec {
    /// 默认 protobuf 嵌套深度 32，独立于字节预算；生产 Gateway 可传入显式运行配置。
    public static let defaultMaximumMessageDepth = 32
    /// 默认未压缩载荷预算 65536 字节。
    public static let defaultMaximumUncompressedPayloadBytes = 65_536
    /// 默认达到 1024 字节才尝试压缩。
    public static let defaultCompressionThresholdBytes = 1_024

    /// 把业务 envelope 编码为完整帧模型，并按收益与扩展比决定是否压缩。
    ///
    /// - Parameters:
    ///   - envelope: 待发送消息，必须包含可映射的消息体和符合帧版本的协议版本。
    ///   - frameVersion: 帧版本；零版本仅允许客户端握手。
    ///   - flags: 必须为空，实际压缩与请求号绑定标志由编码器生成。
    ///   - compression: 已协商的压缩能力，为空时不压缩。
    ///   - maximumUncompressedPayloadBytes: 必须为正的原始载荷预算。
    ///   - compressionThresholdBytes: 非负压缩阈值。
    ///   - maximumExpansionRatio: 必须为正的解压扩展比上限。
    ///   - bindRequestIDToHeader: 仅对当前协议的群事件页面有效，将载荷请求号清零，关联号只放在帧头。
    /// - Returns: 未压缩或 zlib 压缩的帧；压缩无收益或扩展比超限时回退未压缩载荷。
    /// - Throws: 版本、消息体、标志、预算或压缩错误，也可能传播 protobuf 序列化错误。
    ///
    /// 请求号绑定便于复用页面载荷，但不会改变传入的 envelope。此方法生成帧模型，不负责将帧写入 socket。
    public static func encode(
        _ envelope: IMEnvelope,
        frameVersion: UInt8,
        flags: FrameFlags = [],
        compression: NegotiatedFrameCompression? = nil,
        maximumUncompressedPayloadBytes: Int = defaultMaximumUncompressedPayloadBytes,
        maximumMessageSendUncompressedPayloadBytes: Int = MessageSendWireLimits.maximumPayloadBytes,
        compressionThresholdBytes: Int = defaultCompressionThresholdBytes,
        maximumExpansionRatio: Int = ZlibFrameCompression.defaultMaximumExpansionRatio,
        bindRequestIDToHeader: Bool = false
    ) throws -> Frame {
        try encodePayload(envelope, frameVersion: frameVersion, flags: flags,
            compression: compression, maximumUncompressedPayloadBytes: maximumUncompressedPayloadBytes,
            maximumMessageSendUncompressedPayloadBytes: maximumMessageSendUncompressedPayloadBytes,
            compressionThresholdBytes: compressionThresholdBytes, maximumExpansionRatio: maximumExpansionRatio,
            bindRequestIDToHeader: bindRequestIDToHeader, bytes: Data.self) { header, payload, _ in
            Frame(version: header.version, flags: header.flags, command: header.command,
                requestID: header.requestID, payload: payload)
        }
    }

    static func encodeBuffered(
        _ envelope: IMEnvelope,
        frameVersion: UInt8,
        flags: FrameFlags = [],
        compression: NegotiatedFrameCompression? = nil,
        maximumUncompressedPayloadBytes: Int = defaultMaximumUncompressedPayloadBytes,
        maximumMessageSendUncompressedPayloadBytes: Int = MessageSendWireLimits.maximumPayloadBytes,
        compressionThresholdBytes: Int = defaultCompressionThresholdBytes,
        maximumExpansionRatio: Int = ZlibFrameCompression.defaultMaximumExpansionRatio,
        bindRequestIDToHeader: Bool = false
    ) throws -> GatewayOutboundFrame {
        try encodePayload(envelope, frameVersion: frameVersion, flags: flags,
            compression: compression, maximumUncompressedPayloadBytes: maximumUncompressedPayloadBytes,
            maximumMessageSendUncompressedPayloadBytes: maximumMessageSendUncompressedPayloadBytes,
            compressionThresholdBytes: compressionThresholdBytes, maximumExpansionRatio: maximumExpansionRatio,
            bindRequestIDToHeader: bindRequestIDToHeader, bytes: ProtobufOutputBytes.self) { header, payload, _ in
            #if VolatileSendBenchmark
            var frame = GatewayOutboundFrame(header: header, payload: payload)
            if case .messageSendOperationResult(let result)? = envelope.body,
               case .receipt(let receipt)? = result.result, case .accepted? = receipt.outcome {
                frame.benchmarkSendAccepted = true
            }
            return frame
            #else
            return GatewayOutboundFrame(header: header, payload: payload)
            #endif
        }
    }

    static func encodeGroupPageForCache(_ envelope: IMEnvelope, frameVersion: UInt8,
        compression: NegotiatedFrameCompression?, maximumUncompressedPayloadBytes: Int,
        compressionThresholdBytes: Int, maximumExpansionRatio: Int) throws -> (Frame, Int) {
        try encodePayload(envelope, frameVersion: frameVersion, compression: compression,
            maximumUncompressedPayloadBytes: maximumUncompressedPayloadBytes, compressionThresholdBytes: compressionThresholdBytes,
            maximumExpansionRatio: maximumExpansionRatio, bindRequestIDToHeader: true, bytes: Data.self) { header, payload, rawSize in
            (Frame(version: header.version, flags: header.flags, command: header.command, requestID: header.requestID, payload: payload), rawSize)
        }
    }

    static func encodePreparedBroadcastBuffers(
        _ envelope: IMEnvelope,
        frameVersion: UInt8,
        frameLimits: FrameLimits,
        compression: NegotiatedFrameCompression?,
        maximumUncompressedPayloadBytes: Int = defaultMaximumUncompressedPayloadBytes,
        maximumMessageSendUncompressedPayloadBytes: Int = MessageSendWireLimits.maximumPayloadBytes,
        compressionThresholdBytes: Int = defaultCompressionThresholdBytes,
        maximumExpansionRatio: Int = ZlibFrameCompression.defaultMaximumExpansionRatio
    ) -> (uncompressed: ByteBuffer, compressed: ByteBuffer?)? {
        guard maximumUncompressedPayloadBytes > 0,
              maximumMessageSendUncompressedPayloadBytes > 0,
              maximumMessageSendUncompressedPayloadBytes <= MessageSendWireLimits.maximumPayloadBytes,
              compressionThresholdBytes >= 0,
              maximumExpansionRatio > 0,
              let command = try? command(for: envelope),
              (try? validate(envelope: envelope, frameVersion: frameVersion)) != nil
        else { return nil }
        let uncompressedHeader = Frame(
            version: frameVersion,
            flags: [],
            command: command,
            requestID: envelope.requestID,
            payload: Data()
        )
        guard (try? FrameCodec.validateForEncoding(uncompressedHeader, limits: frameLimits)) != nil,
              let uncompressedPayload: ProtobufOutputBytes = try? envelope.serializedBytes()
        else { return nil }
        let payloadLimit = command.isMessageSendOperation
            ? maximumMessageSendUncompressedPayloadBytes
            : maximumUncompressedPayloadBytes
        let wireMaximumPayloadBytes = frameLimits.maximumPayloadBytes(for: command, version: frameVersion)
        let rawSize = uncompressedPayload.count
        guard rawSize <= payloadLimit, rawSize <= wireMaximumPayloadBytes else { return nil }
        let uncompressedFrame = GatewayOutboundFrame(header: uncompressedHeader, payload: uncompressedPayload)
        guard compression == .zlib, rawSize >= compressionThresholdBytes else {
            return (uncompressedFrame.buffer, nil)
        }
        guard let compressed = try? uncompressedFrame.buffer.withUnsafeReadableBytes({ readable -> Data in
            let raw = UnsafeRawBufferPointer(rebasing: readable.dropFirst(Frame.headerLength))
            return try ZlibFrameCompression.compress(RawSpan(_unsafeBytes: raw), maximumInputBytes: payloadLimit)
        }),
            compressed.count < rawSize,
            compressed.count <= wireMaximumPayloadBytes,
            compressed.count <= Int.max / maximumExpansionRatio,
            rawSize <= compressed.count * maximumExpansionRatio
        else {
            return (uncompressedFrame.buffer, nil)
        }
        let compressedHeader = Frame(
            version: frameVersion,
            flags: [.compressed],
            command: command,
            requestID: envelope.requestID,
            payload: Data()
        )
        let compressedFrame = GatewayOutboundFrame(
            header: compressedHeader,
            payload: ProtobufOutputBytes(compressed)
        )
        return (uncompressedFrame.buffer, compressedFrame.buffer)
    }

    private static func encodePayload<Bytes: SwiftProtobufContiguousBytes, Result>(
        _ envelope: IMEnvelope,
        frameVersion: UInt8,
        flags: FrameFlags = [],
        compression: NegotiatedFrameCompression? = nil,
        maximumUncompressedPayloadBytes: Int = defaultMaximumUncompressedPayloadBytes,
        maximumMessageSendUncompressedPayloadBytes: Int = MessageSendWireLimits.maximumPayloadBytes,
        compressionThresholdBytes: Int = defaultCompressionThresholdBytes,
        maximumExpansionRatio: Int = ZlibFrameCompression.defaultMaximumExpansionRatio,
        bindRequestIDToHeader: Bool = false,
        bytes: Bytes.Type,
        finish: (Frame, consuming Bytes, Int) -> Result
    ) throws -> Result {
        guard flags.isEmpty else { throw ServerProtobufFrameCodecError.unsupportedFrameFlags }
        guard maximumUncompressedPayloadBytes > 0,
              maximumMessageSendUncompressedPayloadBytes > 0,
              maximumMessageSendUncompressedPayloadBytes <= MessageSendWireLimits.maximumPayloadBytes,
              compressionThresholdBytes >= 0,
              maximumExpansionRatio > 0
        else {
            throw ServerProtobufFrameCodecError.compressionFailed
        }
        let command = try command(for: envelope)
        try validate(envelope: envelope, frameVersion: frameVersion)
        let payloadLimit = command.isMessageSendOperation ? maximumMessageSendUncompressedPayloadBytes : maximumUncompressedPayloadBytes
        if bindRequestIDToHeader {
            guard command == .groupEventPage else {
                throw ServerProtobufFrameCodecError.unsupportedFrameFlags
            }
        }
        var wireEnvelope = envelope
        var outputFlags: FrameFlags = []
        if bindRequestIDToHeader {
            wireEnvelope.requestID = 0
            outputFlags.insert(.headerBoundRequestID)
        }
        let uncompressed: Bytes = try wireEnvelope.serializedBytes()
        let rawSize = uncompressed.count
        guard rawSize <= payloadLimit else {
            throw ServerProtobufFrameCodecError.uncompressedPayloadTooLarge
        }
        guard compression != nil, uncompressed.count >= compressionThresholdBytes else {
            return finish(.init(version: frameVersion, flags: outputFlags, command: command, requestID: envelope.requestID, payload: Data()), consume uncompressed, rawSize)
        }
        let compressed: Data
        do {
            compressed = try uncompressed.withUnsafeBytes { raw in
                try ZlibFrameCompression.compress(RawSpan(_unsafeBytes: raw), maximumInputBytes: payloadLimit)
            }
        } catch {
            throw ServerProtobufFrameCodecError.compressionFailed
        }
        guard compressed.count < uncompressed.count,
              compressed.count <= Int.max / maximumExpansionRatio,
              uncompressed.count <= compressed.count * maximumExpansionRatio
        else {
            return finish(.init(version: frameVersion, flags: outputFlags, command: command, requestID: envelope.requestID, payload: Data()), consume uncompressed, rawSize)
        }
        outputFlags.insert(.compressed)
        let encodedCompressed = (compressed as? Bytes) ?? Bytes(compressed)
        return finish(.init(version: frameVersion, flags: outputFlags, command: command,
            requestID: envelope.requestID, payload: Data()), consume encodedCompressed, rawSize)
    }

    /// 按当前连接编码合同还原 envelope，并核对帧头与载荷的一致性。
    ///
    /// - Parameters:
    ///   - frame: 已从字节流中提取的完整帧。
    ///   - maximumMessageDepth: 正的 protobuf 嵌套深度上限。
    ///   - compression: 当前已协商的压缩能力；压缩帧要求非空。
    ///   - maximumUncompressedPayloadBytes: 解压后或原始载荷的大小预算。
    ///   - maximumExpansionRatio: 解压路径使用的扩展比上限。
    /// - Returns: 已核对命令、版本与请求号的 envelope；绑定模式从帧头恢复请求号。
    /// - Throws: 未知或不适用标志、未协商压缩、资源预算、protobuf 格式或帧头一致性错误。
    ///
    /// 绑定请求号只允许当前协议的群事件页面，且载荷中请求号必须为零。解码成功不代表命令已获授权。
    public static func decode(
        _ frame: Frame,
        maximumMessageDepth: Int = defaultMaximumMessageDepth,
        compression: NegotiatedFrameCompression? = nil,
        maximumUncompressedPayloadBytes: Int = defaultMaximumUncompressedPayloadBytes,
        maximumMessageSendUncompressedPayloadBytes: Int = MessageSendWireLimits.maximumPayloadBytes,
        maximumExpansionRatio: Int = ZlibFrameCompression.defaultMaximumExpansionRatio
    ) throws -> IMEnvelope {
        try decode(GatewayInboundFrame(frame), maximumMessageDepth: maximumMessageDepth,
            compression: compression, maximumUncompressedPayloadBytes: maximumUncompressedPayloadBytes,
            maximumMessageSendUncompressedPayloadBytes: maximumMessageSendUncompressedPayloadBytes,
            maximumExpansionRatio: maximumExpansionRatio)
    }

    static func decode(
        _ frame: GatewayInboundFrame,
        maximumMessageDepth: Int = defaultMaximumMessageDepth,
        compression: NegotiatedFrameCompression? = nil,
        maximumUncompressedPayloadBytes: Int = defaultMaximumUncompressedPayloadBytes,
        maximumMessageSendUncompressedPayloadBytes: Int = MessageSendWireLimits.maximumPayloadBytes,
        maximumExpansionRatio: Int = ZlibFrameCompression.defaultMaximumExpansionRatio
    ) throws -> IMEnvelope {
        let knownFlags: FrameFlags = [.compressed, .headerBoundRequestID]
        guard frame.flags.subtracting(knownFlags).isEmpty else {
            throw ServerProtobufFrameCodecError.unsupportedFrameFlags
        }
        if frame.flags.contains(.headerBoundRequestID) {
            guard frame.command == .groupEventPage else {
                throw ServerProtobufFrameCodecError.unsupportedFrameFlags
            }
        }
        guard maximumMessageDepth > 0 else { throw ServerProtobufFrameCodecError.invalidMessageDepthLimit }
        guard maximumUncompressedPayloadBytes > 0, maximumMessageSendUncompressedPayloadBytes > 0,
              maximumMessageSendUncompressedPayloadBytes <= MessageSendWireLimits.maximumPayloadBytes else {
            throw ServerProtobufFrameCodecError.uncompressedPayloadTooLarge
        }
        let payloadLimit = frame.command.isMessageSendOperation ? maximumMessageSendUncompressedPayloadBytes : maximumUncompressedPayloadBytes
        var options = BinaryDecodingOptions()
        options.messageDepthLimit = maximumMessageDepth
        var envelope: IMEnvelope
        if frame.flags.contains(.compressed) {
            guard compression != nil else { throw ServerProtobufFrameCodecError.unsupportedCompression }
            let payload: Data
            do {
                payload = try frame.withPayload { bytes in
                    try ZlibFrameCompression.decompress(bytes, maximumOutputBytes: payloadLimit,
                        maximumExpansionRatio: maximumExpansionRatio)
                }
            } catch { throw ServerProtobufFrameCodecError.decompressionFailed }
            do { envelope = try .init(serializedBytes: payload.bytes, options: options) }
            catch { throw ServerProtobufFrameCodecError.payloadDecodeFailed }
            if case .admitted(let ticket) = frame.sendAdmission {
                ticket.resized(to: max(frame.payloadCount, payload.count))
            }
        } else {
            guard frame.payloadCount <= payloadLimit else {
                throw ServerProtobufFrameCodecError.uncompressedPayloadTooLarge
            }
            do {
                envelope = try frame.withPayload { bytes in
                    try .init(serializedBytes: bytes, options: options)
                }
            } catch { throw ServerProtobufFrameCodecError.payloadDecodeFailed }
        }
        if frame.flags.contains(.headerBoundRequestID) {
            guard envelope.requestID == 0 else {
                throw ServerProtobufFrameCodecError.requestIDMismatch
            }
            envelope.requestID = frame.requestID
        } else {
            guard envelope.requestID == frame.requestID else {
                throw ServerProtobufFrameCodecError.requestIDMismatch
            }
        }
        try validate(envelope: envelope, frameVersion: frame.version)
        guard try command(for: envelope) == frame.command else { throw ServerProtobufFrameCodecError.headerCommandMismatch }
        return envelope
    }

    /// 检查载荷与帧版本合同。
    ///
    /// 零版本仅用于客户端初始握手；业务帧只接受当前版本，且载荷与帧头必须一致。
    private static func validate(envelope: IMEnvelope, frameVersion: UInt8) throws {
        if frameVersion == 0 {
            guard case .clientHello? = envelope.body else { throw ServerProtobufFrameCodecError.protocolVersionMismatch }
        } else {
            guard frameVersion == UInt8(IMProtocolVersion.current),
                  envelope.protocolVersion == UInt32(frameVersion) else {
                throw ServerProtobufFrameCodecError.protocolVersionMismatch
            }
        }
    }

    /// 按 protobuf 消息体枚举映射唯一帧命令，缺少消息体时抛出错误。
    ///
    /// 此映射同时包含请求、响应和通知，不构成客户端可发送命令的白名单。
    private static func command(for envelope: IMEnvelope) throws -> FrameCommand {
        switch envelope.body {
        case .deviceRoomProgressReport?: return .deviceRoomProgressReport
        case .deviceRoomProgressRecorded?: return .deviceRoomProgressRecorded
        case .messageSendOperation?: return .messageSendOperation
        case .messageSendOperationRecover?: return .messageSendOperationRecover
        case .messageSendOperationResult?: return .messageSendOperationResult
        case .presencePublicationControl?: return .presencePublicationControl
        case .presencePublicationControlled?: return .presencePublicationControlled
        case .clientHello?: return .clientHello
        case .serverHello?: return .serverHello
        case .authenticate?: return .authenticate
        case .authenticated?: return .authenticated
        case .heartbeat?: return .heartbeat
        case .heartbeatAck?: return .heartbeatAck

        case .messageAccepted?: return .messageAccepted
        case .membershipChanged?: return .membershipChanged

        case .messageWithdrawn?: return .messageWithdrawn

        case .messageEdited?: return .messageEdited
        case .syncPull?: return .syncPull
        case .syncBatch?: return .syncBatch
        case .syncAck?: return .syncAck
        case .resetRequired?: return .resetRequired
        case .snapshotAck?: return .snapshotAck
        case .acknowledged?: return .acknowledged
        case .syncSnapshot?: return .syncSnapshot
        case .snapshotManifest?: return .snapshotManifest
        case .snapshotPagePull?: return .snapshotPagePull
        case .snapshotPage?: return .snapshotPage
        case .realtimeCoverage?: return .realtimeCoverage
        case .syncAvailable?: return .syncAvailable
        case .recordReadReceipt?: return .recordReadReceipt
        case .readReceiptRecorded?: return .readReceiptRecorded
        case .listRoomMembers?: return .listRoomMembers
        case .roomMembersPage?: return .roomMembersPage
        case .groupEventPullBatch?: return .groupEventPullBatch
        case .groupEventPageBatch?: return .groupEventPageBatch
        case .groupEventTailPull?: return .groupEventTailPull
        case .groupEventTailPage?: return .groupEventTailPage
        case .groupEventPull?: return .groupEventPull
        case .groupEventPage?: return .groupEventPage
        case .groupEventSubscribe?: return .groupEventSubscribe
        case .groupEventSubscribed?: return .groupEventSubscribed
        case .groupEventUnsubscribe?: return .groupEventUnsubscribe
        case .groupEventAvailable?: return .groupEventAvailable
        case .strangerMessagePermissionSet?: return .strangerMessagePermissionSet
        case .userAddPermissionSet?: return .userAddPermissionSet
        case .readReceiptPreferencesSet?: return .readReceiptPreferencesSet
        case .listReadReceiptReaders?: return .listReadReceiptReaders
        case .readReceiptReadersPage?: return .readReceiptReadersPage
        case .liveActivityPreferencesSet?: return .liveActivityPreferencesSet
        case .subscribePresence?: return .subscribePresence
        case .presenceSubscribed?: return .presenceSubscribed
        case .unsubscribePresence?: return .unsubscribePresence
        case .subscribeTyping?: return .subscribeTyping
        case .unsubscribeTyping?: return .unsubscribeTyping
        case .setTypingState?: return .setTypingState
        case .typingStateChanged?: return .typingStateChanged
        case .presenceChanged?: return .presenceChanged
        case .getLiveActivityPreferences?: return .getLiveActivityPreferences
        case .liveActivityPreferences?: return .liveActivityPreferences
        case .setConversationState?: return .setConversationState
        case .personalPreferenceReceipt?: return .personalPreferenceReceipt
        case .conversationStateSet?: return .conversationStateSet
        case .pinnedMessageChanged?: return .pinnedMessageChanged
        case .groupAnnouncementChanged?: return .groupAnnouncementChanged
        case .groupRolePermissionsChanged?: return .groupRolePermissionsChanged
        case .groupMemberRoleChanged?: return .groupMemberRoleChanged


        case .getGroupRolePolicyBaseline?: return .getGroupRolePolicyBaseline
        case .groupRolePolicyBaseline?: return .groupRolePolicyBaseline
        case .userRoomDirectoryList?: return .userRoomDirectoryList
        case .userRoomDirectoryPage?: return .userRoomDirectoryPage
        case .roomSyncStateBatch?: return .roomSyncStateBatch
        case .roomSyncStateBatchResult?: return .roomSyncStateBatchResult
        case .accountRoomChangesStart?: return .accountRoomChangesStart
        case .accountRoomChangesReady?: return .accountRoomChangesReady
        case .accountRoomResyncRequired?: return .accountRoomResyncRequired
        case .roomLatestVisibleBatch?: return .roomLatestVisibleBatch
        case .roomLatestVisibleBatchResult?: return .roomLatestVisibleBatchResult
        case .authorPresentationDelta?: return .authorPresentationDelta
        case .authorPresentationEnd?: return .authorPresentationEnd
        case .authorPresentationEnded?: return .authorPresentationEnded
        case .authorPresentationReceipt?: return .authorPresentationReceipt
        case .authorPresentationReceipted?: return .authorPresentationReceipted
        case .authorPresentationInterests?: return .authorPresentationInterests
        case .authorPresentationInterestsReceived?: return .authorPresentationInterestsReceived
        case .authorPresentationStart?: return .authorPresentationStart
        case .authorPresentationStarted?: return .authorPresentationStarted

        case .relationshipChanged?: return .relationshipChanged
        case .userBlockChanged?: return .userBlockChanged
        case .memberMuted?: return .memberMuted
        case .memberRemovedByModerator?: return .memberRemovedByModerator
        case .error?: return .error
        case nil: throw ServerProtobufFrameCodecError.missingEnvelopeBody
        }
    }
}
