import IMV2ServerContracts
import Foundation

/// 只向导出记录指定的固定目标投递，身份不匹配时交由持久任务重试。
public struct V2ConfiguredForwardExportDelivery: V2ForwardExportDelivering {
    private let shardID: String
    private let target: any V2ForwardExportDelivering

    public init(shardID: String, target: any V2ForwardExportDelivering) throws {
        guard !shardID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw V2ForwardDeliveryError.invalidConfiguration
        }
        self.shardID = shardID
        self.target = target
    }

    public func deliver(_ export: V2ForwardExport) async throws -> V2ForwardTerminalReceipt? {
        guard export.intent.targetShardID == shardID else { throw V2ForwardDeliveryError.targetUnavailable }
        return try await target.deliver(export)
    }
}
