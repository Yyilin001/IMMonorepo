import Foundation
import SwiftProtobuf

extension RoomSubscriptionDelivery: ActorProtobufMessage {
    package func protobufBytes() throws -> Data { try Im_Actor_V1_HotSubscriptionDelivery(self).serializedData() }
    package static func fromProtobufBytes(_ bytes: borrowing RawSpan) throws -> Self { try Im_Actor_V1_HotSubscriptionDelivery(serializedBytes: copy bytes).model() }
}
extension RoomSubscriptionDeliveryBatch: ActorProtobufMessage {
    package func protobufBytes() throws -> Data { try Im_Actor_V1_HotDeliveryBatch(self).serializedData() }
    package static func fromProtobufBytes(_ bytes: borrowing RawSpan) throws -> Self { try Im_Actor_V1_HotDeliveryBatch(serializedBytes: copy bytes).model() }
}
extension RoomSubscriptionBatchResult: ActorProtobufMessage {
    package func protobufBytes() throws -> Data { try Im_Actor_V1_HotDeliveryReceipts(self).serializedData() }
    package static func fromProtobufBytes(_ bytes: borrowing RawSpan) throws -> Self { try Im_Actor_V1_HotDeliveryReceipts(serializedBytes: copy bytes).model() }
}
extension RealtimeBatch: ActorProtobufMessage {
    package func protobufBytes() throws -> Data { try Im_Actor_V1_HotRealtimeBatch(self).serializedData() }
    package static func fromProtobufBytes(_ bytes: borrowing RawSpan) throws -> Self { try Im_Actor_V1_HotRealtimeBatch(serializedBytes: copy bytes).model() }
}
extension RealtimeJournalProjectionBatch: ActorProtobufMessage {
    package func protobufBytes() throws -> Data { try Im_Actor_V1_HotJournalBatch(self).serializedData() }
    package static func fromProtobufBytes(_ bytes: borrowing RawSpan) throws -> Self { try Im_Actor_V1_HotJournalBatch(serializedBytes: copy bytes).model() }
}
extension RealtimeJournalProjectionResult: ActorProtobufMessage {
    package func protobufBytes() throws -> Data { try Im_Actor_V1_HotJournalResult(self).serializedData() }
    package static func fromProtobufBytes(_ bytes: borrowing RawSpan) throws -> Self { try Im_Actor_V1_HotJournalResult(serializedBytes: copy bytes).model() }
}
