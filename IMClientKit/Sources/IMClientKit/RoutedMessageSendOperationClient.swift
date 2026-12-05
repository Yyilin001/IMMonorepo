import Foundation
import IMCore

/// Certainty describes whether another submit could duplicate work without recovery.
public enum MessageSendTransportError: Error, Equatable, Sendable {
    case unavailableBeforeSubmission
    case busyBeforeSubmission(Date)
    case outcomeUnknown
    case authenticationRequired
    case invalidResponse
    case unsupportedCapability
    case retryAfter(Date)
}

/// A session witness must be read from the connection immediately before the request.
public struct MessageSendRealtimeReadiness: Equatable, Sendable {
    public let generation: UUID
    public let accountID: UserID
    public let deviceID: DeviceID
    public let protocolVersion: UInt8
    public let maximumPayloadBytes: Int

    public init(generation: UUID, accountID: UserID, deviceID: DeviceID,
                protocolVersion: UInt8, maximumPayloadBytes: Int) {
        self.generation = generation
        self.accountID = accountID
        self.deviceID = deviceID
        self.protocolVersion = protocolVersion
        self.maximumPayloadBytes = maximumPayloadBytes
    }
}

public protocol MessageSendRealtimeClient: MessageSendOperationClient {
    func readiness() async -> MessageSendRealtimeReadiness?
    func canSubmit(_ command: MessageSendOperationCommand) async throws -> Bool
}

public extension MessageSendRealtimeClient {
    func canSubmit(_: MessageSendOperationCommand) async throws -> Bool { true }
}

public struct MessageSendRouteObservation: Sendable {
    public enum Result: Sendable { case receipt, deferred, unresolved, fingerprintConflict, unavailable, unknown, failed, cancelled }
    public enum Reason: Sendable { case selected, recovery, absentSession, payloadLimit }
    public let action: OperationWorkAction
    public let result: Result
    public let reason: Reason
}

/// Product message operations retain one identity on TCP for submission and recovery.
public actor RoutedMessageSendOperationClient: MessageSendOperationClient {
    private let realtime: any MessageSendRealtimeClient
    private let accountID: UserID
    private var observations: [MessageSendRouteObservation] = []

    public init(accountID: UserID, realtime: any MessageSendRealtimeClient) {
        self.accountID = accountID
        self.realtime = realtime
    }

    public func submit(_ command: MessageSendOperationCommand) async throws -> MessageSendOperationRecoveryResult {
        try await execute(accountID: command.command.senderUserID, isRecovery: false, command: command) { client in
            try await client.submit(command)
        }
    }

    public func recover(_ request: MessageSendOperationRecoveryRequest) async throws -> MessageSendOperationRecoveryResult {
        try await execute(accountID: request.identity.accountID, isRecovery: true, command: nil) { client in
            try await client.recover(request)
        }
    }

    public func routeObservations() -> [MessageSendRouteObservation] { observations }

    private func execute(accountID requestedAccount: UserID, isRecovery: Bool, command: MessageSendOperationCommand?,
                         operation: (any MessageSendOperationClient) async throws -> MessageSendOperationRecoveryResult) async throws -> MessageSendOperationRecoveryResult {
        try Task.checkCancellation()
        guard requestedAccount == accountID else { throw OperationWorkError.accountMismatch }
        let ready = await realtime.readiness()
        let reason: MessageSendRouteObservation.Reason = isRecovery ? .recovery :
            (ready?.accountID == accountID ? .selected : .absentSession)
        let action: OperationWorkAction = isRecovery ? .reconcile : .submit
        try Task.checkCancellation()
        if let command, !(try await realtime.canSubmit(command)) {
            record(action, .failed, .payloadLimit)
            throw MessageSendTransportError.unsupportedCapability
        }
        do {
            let result = try await operation(realtime)
            record(action, Self.resultKind(result), reason)
            return result
        } catch {
            if Task.isCancelled { record(action, .cancelled, reason); throw CancellationError() }
            record(action, Self.errorKind(error), reason)
            throw error
        }
    }

    private func record(_ action: OperationWorkAction,
                        _ result: MessageSendRouteObservation.Result, _ reason: MessageSendRouteObservation.Reason) {
        observations.append(.init(action: action, result: result, reason: reason))
        if observations.count > 64 { observations.removeFirst(observations.count - 64) }
    }

    private static func resultKind(_ result: MessageSendOperationRecoveryResult) -> MessageSendRouteObservation.Result {
        switch result {
        case .receipt: .receipt
        case .deferred: .deferred
        case .unresolved: .unresolved
        case .fingerprintConflict: .fingerprintConflict
        }
    }

    private static func errorKind(_ error: any Error) -> MessageSendRouteObservation.Result {
        switch error as? MessageSendTransportError {
        case .unavailableBeforeSubmission: .unavailable
        case .outcomeUnknown: .unknown
        default: .failed
        }
    }

}
