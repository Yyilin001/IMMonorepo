import Foundation

/// Message writes carry one runtime-minted policy execution for their activation.
struct RoomWriteControlResolution: Sendable {
    private let execution: RoomPolicyExecution?

    static var unresolved: Self { .init(execution: nil) }
    var needsPreparation: Bool { execution == nil }
    var roomKinds: [UUID: String]? {
        guard let execution else { return nil }
        return [execution.activation.roomID.uuidValue!: execution.snapshot.roomKind]
    }
    var policies: [DirectSendPolicyCache.Key: DirectSendControlPolicy]? {
        guard let execution else { return nil }
        guard let policy = execution.snapshot.policy else { return [:] }
        return [.init(roomID: execution.activation.roomID.uuidValue!, senderID: policy.sender.userID): policy]
    }
    var policyExecution: RoomPolicyExecution? { execution }
    static func executing(_ execution: RoomPolicyExecution) -> Self { .init(execution: execution) }
}
