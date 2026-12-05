import Foundation
import IMCore

/// The transport owns this ephemeral control; ordinary domain commands retain
/// their existing handler and prepared-page capabilities.
struct PresencePublicationGatewayHandler:GatewayCommandHandler {
    let delegate:any GatewayCommandHandler
    let registry:DeviceConnectionRegistry
    let connectionID:UUID
    func handle(envelope:IMEnvelope,identity:AuthenticatedConnection) async throws -> IMEnvelope {
        try await handle(envelope:envelope,identity:identity,originatingConnectionID:connectionID)
    }
    func handle(envelope:IMEnvelope,identity:AuthenticatedConnection,originatingConnectionID:UUID?) async throws -> IMEnvelope {
        // Route locally before crossing the shared registry actor. Ordinary
        // sends must not queue there just to discover that neither control applies.
        switch envelope.body {
        case .deviceRoomProgressReport:
            if let response = await registry.handleDeviceRoomProgress(envelope, connectionID: connectionID, identity: identity) {
                return response
            }
        case .groupEventSubscribe, .groupEventUnsubscribe:
            if let response = await registry.handleRoomSubscriptionCommand(envelope, connectionID: connectionID, identity: identity) {
                return response
            }
        case .presencePublicationControl(let input):
            return await handlePresencePublication(input, identity: identity)
        default: break
        }
        return try await delegate.handle(envelope:envelope,identity:identity,originatingConnectionID:originatingConnectionID)
    }
    // Keep the control-only response/error state out of every ordinary send's
    // suspended frame; Release allocation samples showed this wrapper retaining it.
    @inline(never)
    private func handlePresencePublication(_ input: IMPresencePublicationControl,
                                          identity: AuthenticatedConnection) async -> IMEnvelope {
        let mode:PresencePublicationMode
        switch input.mode {case .suppressed:mode = .suppressed;case .allowWhenAuthorized:mode = .allowWhenAuthorized;default:return failure("INVALID_ARGUMENT",retryable:false)}
        do {
            try await registry.setPresencePublication(connectionID:connectionID,identity:identity,mode:mode)
            var result=IMEnvelope();result.presencePublicationControlled = .init();result.presencePublicationControlled.mode=input.mode
            return result
        } catch {return failure("UNAVAILABLE",retryable:true)}
    }
    private func failure(_ code:String,retryable:Bool)->IMEnvelope {
        var result=IMEnvelope();result.error = .init();result.error.code=code;result.error.retryable=retryable;return result
    }
}
