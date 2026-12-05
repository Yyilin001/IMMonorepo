import IMServerContracts
import Foundation
import IMActorContracts

/// 持久化目标投递与前台协调器调用同一个 RoomRef 导入能力。
/// 媒体字节复制保有独立工作租约。
public struct ActorForwardImportEndpoint: ForwardExportDelivering {
    private let inbox: any ForwardTerminalReceiptReading
    private let media: (any ForwardMediaImportRunning)?
    private let roomCommand: @Sendable (RoomForwardCommand, ContinuousClock.Instant) async throws -> RoomForwardResult
    private let deadline: @Sendable () -> ContinuousClock.Instant

    public init(inbox: any ForwardTerminalReceiptReading,
                media: (any ForwardMediaImportRunning)? = nil,
                roomCommand: @escaping @Sendable (RoomForwardCommand, ContinuousClock.Instant) async throws -> RoomForwardResult,
                deadline: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.inbox = inbox; self.media = media
        self.roomCommand = roomCommand; self.deadline = deadline
    }

    public func deliver(_ export: ForwardExport) async throws -> ForwardTerminalReceipt? {
        try Task.checkCancellation()
        var outcome = try await importOnce(export)
        if outcome == .pending(.media) {
            guard let media else { throw ForwardDeliveryError.targetUnavailable }
            // 媒体复制是独立的租约工作流：其收件箱与媒体记录携带精确的
            // 导出、所有者纪元、认领、对象和上传身份。
            // 复制就绪不授予消息接受权限。复制后必须通过新的 RoomRef 导入轮次返回，
            // 以重新检查目标成员关系和激活。
            switch try await media.runOnce(exportID: export.intent.exportID) {
            case .ready, .rejected: outcome = try await importOnce(export)
            case .paused: throw ForwardDeliveryError.mediaPaused
            case .idle, .retryScheduled, .superseded: return nil
            }
        }
        if case .pending = outcome { return nil }
        guard let receipt = try await inbox.terminalReceipt(exportID: export.intent.exportID),
              receipt.matches(export) else { throw ForwardDeliveryError.receiptMismatch }
        return receipt
    }

    private func importOnce(_ export: ForwardExport) async throws -> ForwardImportOutcome {
        guard case .imported(let result) = try await roomCommand(
            .importExport(.init(domain: export)), deadline()) else {
            throw ForwardDeliveryError.receiptMismatch
        }
        return try result.toDomain()
    }
}
