import Foundation
import IMV2ActorContracts
import SwiftProtobuf

extension V2ActorRPCRequest: V2ActorProtobufMessage {
    package var usesHotProtobuf: Bool { switch self { case .roomCommand, .messageBatch: true; default: false } }
    package func protobufBytes() throws -> Data {
        var wire = Im_Actor_V1_HotRPCRequest()
        switch self {
        case .roomCommand(let request): wire.roomCommand = try request.hotWire()
        case .messageBatch(let items):
            guard (1...V2RoomMessageBatchItem.maximumCount).contains(items.count) else { throw V2HotPB.Invalid.value }
            wire.messageBatch.items = try items.map { try $0.request.hotWire() }
        default: wire.coldValue = try V2ActorProtobuf.encodeValue(self)
        }
        return try wire.serializedData()
    }
    package static func fromProtobufBytes(_ bytes: borrowing RawSpan) throws -> Self {
        let wire = try Im_Actor_V1_HotRPCRequest(serializedBytes: copy bytes); try V2HotPB.check(wire)
        switch wire.operation {
        case .roomCommand(let value): return .roomCommand(try value.model())
        case .messageBatch(let batch):
            try V2HotPB.check(batch, (1...V2RoomMessageBatchItem.maximumCount).contains(batch.items.count))
            return .messageBatch(try batch.items.map { item in
                guard case .messaging(.sendOperation(let operation)) = try item.model() else {
                    throw V2HotPB.Invalid.value
                }
                return .init(operation: operation)
            })
        case .coldValue(let bytes): let value = try V2ActorProtobuf.decodeValue(Self.self, from: bytes); guard !value.usesHotProtobuf else { throw V2HotPB.Invalid.value }; return value
        default: throw V2HotPB.Invalid.value
        }
    }
}
extension V2ActorRPCResponse: V2ActorProtobufMessage {
    package var usesHotProtobuf: Bool { switch self { case .result, .acknowledged, .messageBatch: true; default: false } }
    package func protobufBytes() throws -> Data {
        var wire = Im_Actor_V1_HotRPCResponse()
        switch self {
        case .result(let response): wire.response = try response.hotWire()
        case .acknowledged: wire.acknowledged = .init()
        case .messageBatch(let items):
            guard items.count <= V2RoomMessageBatchItem.maximumCount else { throw V2HotPB.Invalid.value }
            wire.messageBatch.items = try items.map { item in
                var value = Im_Actor_V1_HotMessageBatchItemResult()
                guard (0..<V2RoomMessageBatchItem.maximumCount).contains(item.index) else { throw V2HotPB.Invalid.value }
                value.index = UInt32(item.index)
                switch item.outcome {
                case .result(let response): value.response = try response.hotWire()
                case .failure(let failure): value.failure = try V2ActorProtobuf.encodeValue(failure)
                }
                return value
            }
        default: wire.coldValue = try V2ActorProtobuf.encodeValue(self)
        }
        return try wire.serializedData()
    }
    package static func fromProtobufBytes(_ bytes: borrowing RawSpan) throws -> Self {
        let wire = try Im_Actor_V1_HotRPCResponse(serializedBytes: copy bytes); try V2HotPB.check(wire)
        switch wire.result {
        case .response(let value): return .result(try value.model())
        case .acknowledged(let value): try V2HotPB.check(value); return .acknowledged
        case .messageBatch(let batch):
            try V2HotPB.check(batch, batch.items.count <= V2RoomMessageBatchItem.maximumCount)
            return .messageBatch(try batch.items.map { item in
                let index = Int(item.index)
                try V2HotPB.check(item, item.hasIndex && index < V2RoomMessageBatchItem.maximumCount)
                switch item.outcome {
                case .response(let response): return .init(index: index, outcome: .result(try response.model()))
                case .failure(let failure):
                    return .init(index: index, outcome: .failure(try V2ActorProtobuf.decodeValue(V2RoomCallFailure.self, from: failure)))
                case nil: throw V2HotPB.Invalid.value
                }
            })
        case .coldValue(let bytes): let value = try V2ActorProtobuf.decodeValue(Self.self, from: bytes); guard !value.usesHotProtobuf else { throw V2HotPB.Invalid.value }; return value
        default: throw V2HotPB.Invalid.value
        }
    }
}
