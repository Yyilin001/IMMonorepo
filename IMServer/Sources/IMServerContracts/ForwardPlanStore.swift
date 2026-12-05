import Foundation
import IMCore

public enum ForwardPlanStoreError: Error, Sendable {
    case admissionUnavailable
}

public protocol ForwardPlanStoring: Sendable {
    func submit(_ command: ForwardPlanOperationCommand) async throws -> ForwardPlanRecoveryResult
    func recover(_ request: ForwardPlanRecoveryRequest) async throws -> ForwardPlanRecoveryResult
    func dueCommands(limit: Int) async throws -> [ForwardPlanOperationCommand]
    func deferNextAction(_ command: ForwardPlanOperationCommand) async throws
    func claimNext(_ command: ForwardPlanOperationCommand) async throws -> ForwardMessagesCommand?
    func record(_ child: ForwardPlanChildReceipt, command: ForwardPlanOperationCommand) async throws -> ForwardPlanRecoveryResult
}
