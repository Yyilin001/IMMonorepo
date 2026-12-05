import Foundation
import IMActorContracts
import IMCore

extension RoomRefAdministrationClient {
    public func admitGroupCapability(_ intent:GroupCapabilityIntent) async throws -> GroupCapabilityAdmissionResult {
        guard case .groupCapabilityAdmission(let value)=try await command(.groupCapabilityAdmit(intent),actor:intent.identity.accountID) else { throw RoomCallFailure.outcomeUnknown }
        if case .admitted(let admission)=value { guard admission.validates(intent:intent) else { throw RoomCallFailure.outcomeUnknown } }
        return value
    }
    public func submitGroupCapability(_ input:GroupCapabilityCommand) async throws -> GroupCapabilityRecoveryResult {
        guard case .groupCapabilityRecovery(let value)=try await command(.groupCapabilitySubmit(input),actor:input.identity.accountID) else { throw RoomCallFailure.outcomeUnknown }
        if case .receipt(let receipt)=value { guard receipt.validates(command:input) else { throw RoomCallFailure.outcomeUnknown } }
        if case .deferred(let hint)=value { guard hint.identity==input.identity,hint.fingerprint==(try input.fingerprint) else { throw RoomCallFailure.outcomeUnknown } }
        return value
    }
    public func recoverGroupCapability(_ input:GroupCapabilityRecoveryRequest) async throws -> GroupCapabilityRecoveryResult {
        guard case .groupCapabilityRecovery(let value)=try await command(.groupCapabilityRecover(input),actor:input.identity.accountID) else { throw RoomCallFailure.outcomeUnknown }
        if case .receipt(let receipt)=value { guard receipt.identity==input.identity,receipt.fingerprint==input.fingerprint else { throw RoomCallFailure.outcomeUnknown } }
        if case .deferred(let hint)=value { guard hint.identity==input.identity,hint.fingerprint==input.fingerprint else { throw RoomCallFailure.outcomeUnknown } }
        return value
    }
    public func pinnedBaseline(actorUserID:UserID,roomID:RoomID,messageID:MessageID) async throws -> PinnedMessageBaseline {
        let input=PinnedMessageBaselineQuery(roomID:roomID,actorUserID:actorUserID,messageID:messageID)
        guard case .administration(let result)=try await caller.call(.administrationQuery(.pinnedBaseline(input)),actor:actorUserID) else { throw RoomCallFailure.outcomeUnknown }
        if case .failure(let failure)=result { throw try failure.domainError() }
        guard case .pinnedBaseline(let value)=result,value.roomID==roomID,value.messageID==messageID else { throw RoomCallFailure.outcomeUnknown }
        return value
    }
}
