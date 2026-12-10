import IMServerContracts
import Foundation

/// 只向导出记录指定的已配置目标分片投递，身份不匹配时交由持久任务重试。
public struct ConfiguredForwardExportDelivery: ForwardExportDelivering {
    private let targets: [String: any ForwardExportDelivering]

    public init(shardID: String, target: any ForwardExportDelivering) throws {
        guard !shardID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ForwardDeliveryError.invalidConfiguration
        }
        self.targets = [shardID: target]
    }

    public init(targets: [String: any ForwardExportDelivering]) throws {
        guard !targets.isEmpty,
              targets.keys.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw ForwardDeliveryError.invalidConfiguration
        }
        self.targets = targets
    }

    public func deliver(_ export: ForwardExport) async throws -> ForwardTerminalReceipt? {
        guard let target = targets[export.intent.targetShardID] else {
            throw ForwardDeliveryError.targetUnavailable
        }
        return try await target.deliver(export)
    }
}
