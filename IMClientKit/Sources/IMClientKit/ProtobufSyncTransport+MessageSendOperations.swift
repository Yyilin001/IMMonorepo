import Foundation
import IMCore

/// Shares the sync transport's request counter and the authenticated socket.
public struct ProtobufMessageSendOperationClient: MessageSendRealtimeClient {
    private let transport: ProtobufSyncTransport
    private let connection: TLSFrameConnection

    public init(transport: ProtobufSyncTransport, connection: TLSFrameConnection) {
        self.transport = transport
        self.connection = connection
    }

    public func readiness() async -> MessageSendRealtimeReadiness? {
        await connection.messageSendSession()
    }

    public func canSubmit(_ command: MessageSendOperationCommand) async throws -> Bool {
        guard let session = await connection.messageSendSession() else { return true }
        var envelope = IMEnvelope()
        envelope.messageSendOperation = try MessageSendOperationWireCodec.encode(command: command)
        return try serializedSize(envelope, version: session.protocolVersion) <= session.maximumPayloadBytes
    }

    public func submit(_ command: MessageSendOperationCommand) async throws -> MessageSendOperationRecoveryResult {
        var envelope = IMEnvelope()
        envelope.messageSendOperation = try MessageSendOperationWireCodec.encode(command: command)
        return try await send(envelope, accountID: command.command.senderUserID,
                              identity: command.identity, fingerprint: command.fingerprint)
    }

    public func recover(_ request: MessageSendOperationRecoveryRequest) async throws -> MessageSendOperationRecoveryResult {
        var envelope = IMEnvelope()
        envelope.messageSendOperationRecover = try MessageSendOperationWireCodec.encode(recovery: request)
        return try await send(envelope, accountID: request.identity.accountID,
                              identity: request.identity, fingerprint: request.fingerprint)
    }

    private func send(_ envelope: IMEnvelope, accountID: UserID,
                      identity: OperationIdentity, fingerprint: OperationFingerprint) async throws -> MessageSendOperationRecoveryResult {
        try Task.checkCancellation()
        guard let session = await connection.messageSendSession() else {
            throw MessageSendTransportError.unavailableBeforeSubmission
        }
        guard session.accountID == accountID else { throw MessageSendTransportError.authenticationRequired }
        guard try serializedSize(envelope, version: session.protocolVersion) <= session.maximumPayloadBytes else {
            throw MessageSendTransportError.unsupportedCapability
        }
        try await connection.requireMessageSendSession(session)
        let response: IMEnvelope
        do {
            response = try await MessageSendConnectionScope.$generation.withValue(session.generation) {
                try await transport.requestEnvelope(envelope, maximumMessageSendPayloadBytes: session.maximumPayloadBytes)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as MessageSendTransportError {
            throw error
        } catch let error as TLSFrameConnectionError {
            switch error {
            case .notConnected:
                throw MessageSendTransportError.unavailableBeforeSubmission
            case .tooManyPendingRequests:
                throw MessageSendTransportError.busyBeforeSubmission(Date().addingTimeInterval(0.5))
            case .authenticationFailed:
                throw MessageSendTransportError.authenticationRequired
            default:
                throw MessageSendTransportError.outcomeUnknown
            }
        } catch let error as RealtimeTransportError {
            if case .server(let code, let retryable, let retryAfterSeconds, _) = error,
               retryable || code == "SERVER_BUSY" || retryAfterSeconds > 0 {
                throw MessageSendTransportError.retryAfter(Date().addingTimeInterval(max(0.5, TimeInterval(retryAfterSeconds))))
            }
            throw MessageSendTransportError.invalidResponse
        } catch {
            // Once requestEnvelope starts, local decoding failures cannot prove
            // whether the server committed the command.
            throw MessageSendTransportError.outcomeUnknown
        }
        return try Self.decodeCorrelatedResponse(response, identity: identity, fingerprint: fingerprint)
    }

    /// Only called after requestEnvelope has verified the request ID and wire
    /// version. SERVER_BUSY is emitted before message dispatch by Gateway's
    /// connection/process budget or foreground admission; UNAVAILABLE can also
    /// represent a lost COMMIT acknowledgement and does not prove rejection.
    static func decodeCorrelatedResponse(_ response: IMEnvelope,
        identity: OperationIdentity, fingerprint: OperationFingerprint
    ) throws -> MessageSendOperationRecoveryResult {
        if case .error(let error)? = response.body {
            if error.code == "SERVER_BUSY" {
                return .deferred(try .init(identity: identity, fingerprint: fingerprint,
                    reason: .admissionUnavailable,
                    retryAfterMilliseconds: max(500, UInt64(error.retryAfterSeconds) * 1_000)))
            }
            if error.retryable || error.retryAfterSeconds > 0 {
                throw MessageSendTransportError.retryAfter(Date().addingTimeInterval(max(0.5, TimeInterval(error.retryAfterSeconds))))
            }
            if error.code == "UNAUTHENTICATED" { throw MessageSendTransportError.authenticationRequired }
            if error.code == "UNSUPPORTED_VERSION" { throw MessageSendTransportError.unsupportedCapability }
            throw MessageSendTransportError.invalidResponse
        }
        guard case .messageSendOperationResult(let wire)? = response.body else {
            throw MessageSendTransportError.invalidResponse
        }
        let result: MessageSendOperationRecoveryResult
        do { result = try MessageSendOperationWireCodec.decode(result: wire) }
        catch { throw MessageSendTransportError.invalidResponse }
        switch result {
        case .receipt(let receipt):
            guard receipt.validates(identity: identity, fingerprint: fingerprint) else { throw MessageSendTransportError.invalidResponse }
        case .deferred(let hint):
            guard hint.validates(identity: identity, fingerprint: fingerprint) else { throw MessageSendTransportError.invalidResponse }
        case .unresolved, .fingerprintConflict: break
        }
        return result
    }

    private func serializedSize(_ envelope: IMEnvelope, version: UInt8) throws -> Int {
        var sized = envelope
        sized.requestID = UInt64.max
        sized.protocolVersion = UInt32(version)
        return try sized.serializedData().count
    }
}
