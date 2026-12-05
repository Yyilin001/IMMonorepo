import Foundation
import IMActorContracts
import IMCore

extension RoomRefAdministrationClient {
    public func messageModerationBaseline(_ query:MessageModerationBaselineQuery) async throws -> MessageModerationBaseline {
        guard case .administration(let result)=try await caller.call(.administrationQuery(.messageModerationBaseline(query)),actor:query.actorUserID),
              case .messageModerationBaseline(let baseline)=result,baseline.roomID==query.roomID,baseline.messageID==query.messageID else {throw RoomCallFailure.outcomeUnknown}
        return baseline
    }
    public func admitMessageModeration(_ intent:MessageModerationIntent) async throws -> MessageModerationAdmissionResult {
        guard case .messageModerationAdmission(let result)=try await command(.messageModerationAdmission(intent),actor:intent.actorUserID) else {throw RoomCallFailure.outcomeUnknown}
        switch result {
        case .admitted(let context):guard context.validates(intent:intent) else {throw RoomCallFailure.outcomeUnknown}
        case .terminal(let receipt):guard receipt.validates(intent:intent) else {throw RoomCallFailure.outcomeUnknown}
        default:break
        }
        return result
    }
    public func submitMessageModeration(_ input:MessageModerationCommand) async throws -> MessageModerationRecoveryResult {
        guard case .messageModerationRecovery(let result)=try await command(.messageModerationSubmit(input),actor:input.intent.actorUserID) else {throw RoomCallFailure.outcomeUnknown}
        return try verified(result,intent:input.intent)
    }
    public func recoverMessageModeration(_ input:MessageModerationRecoveryRequest) async throws -> MessageModerationRecoveryResult {
        guard case .messageModerationRecovery(let result)=try await command(.messageModerationRecovery(input),actor:input.intent.actorUserID) else {throw RoomCallFailure.outcomeUnknown}
        return try verified(result,intent:input.intent)
    }
    private func verified(_ result:MessageModerationRecoveryResult,intent:MessageModerationIntent) throws -> MessageModerationRecoveryResult {
        if case .receipt(let receipt)=result {guard receipt.validates(intent:intent) else {throw RoomCallFailure.outcomeUnknown}}
        if case .deferred(let hint)=result {guard hint.identity==(try intent.identity),hint.fingerprint==(try intent.fingerprint) else {throw RoomCallFailure.outcomeUnknown}}
        return result
    }
}
