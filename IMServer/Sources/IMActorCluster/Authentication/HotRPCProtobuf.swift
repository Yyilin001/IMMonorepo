import Foundation
import IMActorContracts
import SwiftProtobuf

extension ActorRPCRequest: ActorProtobufMessage {
    package var usesHotProtobuf: Bool { switch self { case .roomCommand, .messageBatch: true; default: false } }
    package func protobufBytes() throws -> Data {
        var wire = Im_Actor_V1_HotRPCRequest()
        switch self {
        case .roomCommand(let request): wire.roomCommand = try request.hotWire()
        case .messageBatch(let items):
            guard (1...RoomMessageBatchItem.maximumCount).contains(items.count) else { throw HotPB.Invalid.value }
            wire.messageBatch.items = try items.map { try $0.request.hotWire() }
        default: wire.coldValue = try ActorProtobuf.encodeValue(self)
        }
        return try wire.serializedData()
    }
    package static func fromProtobufBytes(_ bytes: borrowing RawSpan) throws -> Self {
        let wire = try Im_Actor_V1_HotRPCRequest(serializedBytes: copy bytes); try HotPB.check(wire)
        switch wire.operation {
        case .roomCommand(let value): return .roomCommand(try value.model())
        case .messageBatch(let batch):
            try HotPB.check(batch, (1...RoomMessageBatchItem.maximumCount).contains(batch.items.count))
            return .messageBatch(try batch.items.map { item in
                guard case .messaging(.sendOperation(let operation)) = try item.model() else {
                    throw HotPB.Invalid.value
                }
                return .init(operation: operation)
            })
        case .coldValue(let bytes): let value = try ActorProtobuf.decodeValue(Self.self, from: bytes); guard !value.usesHotProtobuf else { throw HotPB.Invalid.value }; return value
        default: throw HotPB.Invalid.value
        }
    }
}
extension ActorRPCResponse: ActorProtobufMessage {
    package var usesHotProtobuf: Bool { switch self { case .result, .acknowledged, .messageBatch: true; default: false } }
    package func protobufBytes() throws -> Data {
        var wire = Im_Actor_V1_HotRPCResponse()
        switch self {
        case .result(let response): wire.response = try response.hotWire()
        case .acknowledged: wire.acknowledged = .init()
        case .messageBatch(let items):
            guard items.count <= RoomMessageBatchItem.maximumCount else { throw HotPB.Invalid.value }
            wire.messageBatch.items = try items.map { item in
                var value = Im_Actor_V1_HotMessageBatchItemResult()
                guard (0..<RoomMessageBatchItem.maximumCount).contains(item.index) else { throw HotPB.Invalid.value }
                value.index = UInt32(item.index)
                switch item.outcome {
                case .result(let response): value.response = try response.hotWire()
                case .failure(let failure): value.failure = try ActorProtobuf.encodeValue(failure)
                }
                return value
            }
        default: wire.coldValue = try ActorProtobuf.encodeValue(self)
        }
        return try wire.serializedData()
    }
    package static func fromProtobufBytes(_ bytes: borrowing RawSpan) throws -> Self {
        let wire = try Im_Actor_V1_HotRPCResponse(serializedBytes: copy bytes); try HotPB.check(wire)
        switch wire.result {
        case .response(let value): return .result(try value.model())
        case .acknowledged(let value): try HotPB.check(value); return .acknowledged
        case .messageBatch(let batch):
            try HotPB.check(batch, batch.items.count <= RoomMessageBatchItem.maximumCount)
            return .messageBatch(try batch.items.map { item in
                let index = Int(item.index)
                try HotPB.check(item, item.hasIndex && index < RoomMessageBatchItem.maximumCount)
                switch item.outcome {
                case .response(let response): return .init(index: index, outcome: .result(try response.model()))
                case .failure(let failure):
                    return .init(index: index, outcome: .failure(try ActorProtobuf.decodeValue(RoomCallFailure.self, from: failure)))
                case nil: throw HotPB.Invalid.value
                }
            })
        case .coldValue(let bytes): let value = try ActorProtobuf.decodeValue(Self.self, from: bytes); guard !value.usesHotProtobuf else { throw HotPB.Invalid.value }; return value
        default: throw HotPB.Invalid.value
        }
    }
}
