import IMServerContracts
import Foundation

/// 只向导出记录指定的固定目标投递，身份不匹配时交由持久任务重试。
public struct ConfiguredForwardExportDelivery: ForwardExportDelivering {
    private let shardID: String
    private let target: any ForwardExportDelivering

    public init(shardID: String, target: any ForwardExportDelivering) throws {
        guard !shardID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ForwardDeliveryError.invalidConfiguration
        }
        self.shardID = shardID
        self.target = target
    }

    public func deliver(_ export: ForwardExport) async throws -> ForwardTerminalReceipt? {
        guard export.intent.targetShardID == shardID else { throw ForwardDeliveryError.targetUnavailable }
        return try await target.deliver(export)
    }
}
