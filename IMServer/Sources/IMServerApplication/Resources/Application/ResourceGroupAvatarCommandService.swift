import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

/// Control authenticates the account/device; the room Actor owns the mutation and
/// immutable receipt. No storage implementation or signing operation is involved.
public struct ResourceGroupAvatarCommandService: Sendable {
    private let readDevice: @Sendable (UserID, DeviceID) async throws -> GroupAvatarDeviceObservation
    private let submit: @Sendable (UserID, GroupAvatarCommand, ContinuousClock.Instant) async throws -> GroupCapabilitiesOutcome<GroupAvatarChange>
    private let recovery: (@Sendable (UserID, GroupAvatarRecoveryRequest, ContinuousClock.Instant) async throws -> GroupAvatarRecoveryResult)?
    private let admission = GroupAvatarCommandAdmission()

    public init(readDevice: @escaping @Sendable (UserID, DeviceID) async throws -> GroupAvatarDeviceObservation,
         recovery: (@Sendable (UserID, GroupAvatarRecoveryRequest, ContinuousClock.Instant) async throws -> GroupAvatarRecoveryResult)? = nil,
         submit: @escaping @Sendable (UserID, GroupAvatarCommand, ContinuousClock.Instant) async throws -> GroupCapabilitiesOutcome<GroupAvatarChange>) {
        self.readDevice = readDevice; self.submit = submit; self.recovery = recovery
    }

    public func execute(_ command: GroupAvatarCommand, actorUserID: UserID, deviceID: DeviceID) async throws -> GroupAvatarCommandResponse {
        try Task.checkCancellation()
        guard let actor = actorUserID.uuidValue, let device = deviceID.uuidValue else { throw MediaStoreError.uploadNotAuthorized }
        guard await admission.enter(deviceID) else { throw ResourceProviderError.throttled(retryAfter: 1) }
        do {
            let response = try await executeAdmitted(command, actor: actor, device: device)
            await admission.leave(deviceID)
            return response
        } catch { await admission.leave(deviceID); throw error }
    }

    public func recover(_ request: GroupAvatarRecoveryRequest, actorUserID: UserID, deviceID: DeviceID) async throws -> GroupAvatarRecoveryResponse {
        try Task.checkCancellation()
        guard let actor = actorUserID.uuidValue, let device = deviceID.uuidValue else { throw MediaStoreError.uploadNotAuthorized }
        guard await admission.enter(deviceID) else { throw ResourceProviderError.throttled(retryAfter: 1) }
        do {
            guard let recovery else { throw ResourceProviderError.configurationInvalid }
            let deadline = try await authorizedDeadline(actor: actor, device: device)
            let value = try await recovery(actorUserID, request, deadline)
            let response = try GroupAvatarRecoveryResponse(actorUserID: actorUserID, deviceID: deviceID, request: request, result: value)
            await admission.leave(deviceID)
            return response
        } catch { await admission.leave(deviceID); throw error }
    }

    private func authorizedDeadline(actor: UUID, device: UUID) async throws -> ContinuousClock.Instant {
        let started = ContinuousClock.now
        let observation = try await readDevice(.init(uuid: actor), .init(uuid: device))
        // Start before the control read, so its latency cannot extend the grant.
        let remaining = min(10, observation.expiresAt.timeIntervalSince(observation.observedAt))
        guard remaining.isFinite, remaining > 0 else { throw MediaStoreError.uploadNotAuthorized }
        let deadline = started + .seconds(remaining)
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        return deadline
    }

    private func executeAdmitted(_ command: GroupAvatarCommand, actor: UUID, device: UUID) async throws -> GroupAvatarCommandResponse {
        let deadline = try await authorizedDeadline(actor: actor, device: device)
        let outcome: GroupAvatarCommandResponse.Outcome
        do {
            switch try await submit(.init(uuid: actor), command, deadline) {
            case .applied(let value), .idempotent(let value): outcome = .committed(value)
            case .revisionConflict: outcome = .revisionConflict
            case .idempotencyConflict: outcome = .idempotencyConflict
            case .rateLimited(let seconds): throw ResourceProviderError.throttled(retryAfter: TimeInterval(max(1, min(60, seconds))))
            case .unavailable: throw ResourceProviderError.temporarilyUnavailable
            case .alreadyInDesiredState: throw RoomCallFailure.outcomeUnknown
            }
        } catch GroupCapabilitiesStoreError.resourceUnavailable { outcome = .resourceUnavailable
        } catch GroupCapabilitiesStoreError.actorNotMember { outcome = .forbidden
        } catch GroupCapabilitiesStoreError.actorNotAuthorized { outcome = .forbidden
        } catch GroupCapabilitiesStoreError.roomNotFound { outcome = .forbidden
        } catch GroupCapabilitiesStoreError.notGroupRoom { outcome = .forbidden }
        // Do not turn a known durable receipt into a denial after the mutation.
        // The caller must replay this exact command if the HTTP response is lost.
        return try .init(actorUserID: .init(uuid: actor), deviceID: .init(uuid: device), command: command, outcome: outcome)
    }
}

public struct GroupAvatarDeviceObservation: Sendable {
    public let expiresAt: Date
    public let observedAt: Date
    public init(expiresAt: Date, observedAt: Date) {
        self.expiresAt = expiresAt; self.observedAt = observedAt
    }
}
private actor GroupAvatarCommandAdmission {
    private var devices: Set<DeviceID> = []
    func enter(_ device: DeviceID) -> Bool {
        guard devices.count < 32, !devices.contains(device) else { return false }
        devices.insert(device); return true
    }
    func leave(_ device: DeviceID) { devices.remove(device) }
}
