import Foundation
import IMCore
import IMActorContracts

extension RoomRefAdministrationClient {
    public func admitMembershipOperation(_ intent:MembershipIntent) async throws -> MembershipAdmissionResult {
        guard case .membershipAdmission(let result)=try await command(.membershipAdmission(intent),actor:intent.actorUserID) else { throw RoomCallFailure.outcomeUnknown }
        if case .admitted(let context)=result { guard context.validates(intent:intent) else { throw RoomCallFailure.outcomeUnknown } }
        return result
    }
    public func submitMembershipOperation(_ input:MembershipOperationCommand) async throws -> MembershipRecoveryResult {
        guard case .membershipRecovery(let result)=try await command(.membershipSubmit(input),actor:input.intent.actorUserID) else { throw RoomCallFailure.outcomeUnknown }
        if case .receipt(let receipt)=result { guard receipt.validates(command:input) else { throw RoomCallFailure.outcomeUnknown } }
        if case .deferred(let hint)=result { guard hint.identity == (try input.identity),hint.fingerprint == (try input.fingerprint) else { throw RoomCallFailure.outcomeUnknown } }
        return result
    }
    public func recoverMembershipOperation(_ input:MembershipRecoveryRequest) async throws -> MembershipRecoveryResult {
        guard case .membershipRecovery(let result)=try await command(.membershipRecovery(input),actor:input.identity.accountID) else { throw RoomCallFailure.outcomeUnknown }
        if case .receipt(let receipt)=result { guard receipt.identity==input.identity,receipt.fingerprint==input.fingerprint else { throw RoomCallFailure.outcomeUnknown } }
        if case .deferred(let hint)=result { guard hint.identity==input.identity,hint.fingerprint==input.fingerprint else { throw RoomCallFailure.outcomeUnknown } }
        return result
    }

}
