import Foundation
import IMV2Core

/// The transport owns this ephemeral control; ordinary domain commands retain
/// their existing handler and prepared-page capabilities.
struct V2PresencePublicationGatewayHandler:V2GatewayCommandHandler {
    let delegate:any V2GatewayCommandHandler
    let registry:V2DeviceConnectionRegistry
    let connectionID:UUID
    func handle(envelope:IMV2Envelope,identity:V2AuthenticatedConnection) async throws -> IMV2Envelope {
        try await handle(envelope:envelope,identity:identity,originatingConnectionID:connectionID)
    }
    func handle(envelope:IMV2Envelope,identity:V2AuthenticatedConnection,originatingConnectionID:UUID?) async throws -> IMV2Envelope {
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
    private func handlePresencePublication(_ input: IMV2PresencePublicationControl,
                                          identity: V2AuthenticatedConnection) async -> IMV2Envelope {
        let mode:V2PresencePublicationMode
        switch input.mode {case .suppressed:mode = .suppressed;case .allowWhenAuthorized:mode = .allowWhenAuthorized;default:return failure("INVALID_ARGUMENT",retryable:false)}
        do {
            try await registry.setPresencePublication(connectionID:connectionID,identity:identity,mode:mode)
            var result=IMV2Envelope();result.presencePublicationControlled = .init();result.presencePublicationControlled.mode=input.mode
            return result
        } catch {return failure("UNAVAILABLE",retryable:true)}
    }
    private func failure(_ code:String,retryable:Bool)->IMV2Envelope {
        var result=IMV2Envelope();result.error = .init();result.error.code=code;result.error.retryable=retryable;return result
    }
}
