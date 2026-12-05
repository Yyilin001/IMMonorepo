import Foundation
import Testing
@testable import IMCore

struct MemberAdministrationOperationTests {
    @Test func originalConfirmationAndMembershipAreFrozen() throws {
        let actor=UserID(uuid:UUID()),target=UserID(uuid:UUID()),room=RoomID(uuid:UUID()),operation=ModerationOperationID(uuid:UUID())
        let intent=try MemberAdministrationIntent(roomID:room,actorUserID:actor,operationID:operation,targetUserID:target,action:.mute(untilMilliseconds:300_000),reasonCode:.init("spam"),expectedMembershipRevision:12,confirmedUntilMilliseconds:120_000)
        let admission=try MemberAdministrationAdmission(id:.init(uuid:UUID()),identity:intent.identity,intentFingerprint:intent.fingerprint,membershipRevision:12,targetJoinedRevision:9,issuedAtMilliseconds:10_000,expiresAtMilliseconds:120_000)
        let command=try MemberAdministrationCommand(intent:intent,admission:admission)
        #expect(try JSONDecoder().decode(MemberAdministrationCommand.self,from:JSONEncoder().encode(command))==command)
        #expect(intent.kind == .memberMute)
        let newConfirmation=try MemberAdministrationIntent(roomID:room,actorUserID:actor,operationID:operation,targetUserID:target,action:intent.action,reasonCode:intent.reasonCode,expectedMembershipRevision:12,confirmedUntilMilliseconds:130_000)
        #expect(try newConfirmation.fingerprint != intent.fingerprint)
        #expect(!admission.validates(intent:newConfirmation))
        let newMembership=try MemberAdministrationIntent(roomID:room,actorUserID:actor,operationID:operation,targetUserID:target,action:intent.action,reasonCode:intent.reasonCode,expectedMembershipRevision:13,confirmedUntilMilliseconds:120_000)
        #expect(!admission.validates(intent:newMembership))
        #expect(throws:MemberAdministrationValidationError.invalidAdmission) {
            try MemberAdministrationAdmission(id:.init(uuid:UUID()),identity:intent.identity,intentFingerprint:intent.fingerprint,membershipRevision:12,targetJoinedRevision:13,issuedAtMilliseconds:1,expiresAtMilliseconds:100)
        }
        #expect(throws:MemberAdministrationValidationError.invalidAdmission) {
            try MemberAdministrationAdmission(id:.init(uuid:UUID()),identity:intent.identity,intentFingerprint:intent.fingerprint,membershipRevision:12,targetJoinedRevision:9,issuedAtMilliseconds:1,expiresAtMilliseconds:120_002)
        }
        #expect(throws:MemberAdministrationValidationError.invalidIntent) {
            try MemberAdministrationIntent(roomID:room,actorUserID:actor,operationID:operation,targetUserID:actor,action:.remove,reasonCode:.init("spam"),expectedMembershipRevision:12,confirmedUntilMilliseconds:120_000)
        }
        var json=try JSONSerialization.jsonObject(with:JSONEncoder().encode(intent)) as! [String:Any]
        json["reasonCode"]=["rawValue":"unsafe reason"]
        let invalid=try JSONSerialization.data(withJSONObject:json)
        #expect(throws:(any Error).self) { try JSONDecoder().decode(MemberAdministrationIntent.self,from:invalid) }
    }
    @Test func immutableReceiptBindsActionAndResultRevision() throws {
        let actor=UserID(uuid:UUID()),target=UserID(uuid:UUID()),room=RoomID(uuid:UUID())
        let intent=try MemberAdministrationIntent(roomID:room,actorUserID:actor,operationID:.init(uuid:UUID()),targetUserID:target,action:.remove,reasonCode:.init("spam"),expectedMembershipRevision:12,confirmedUntilMilliseconds:120_000)
        let admission=try MemberAdministrationAdmission(id:.init(uuid:UUID()),identity:intent.identity,intentFingerprint:intent.fingerprint,membershipRevision:12,targetJoinedRevision:9,issuedAtMilliseconds:10_000,expiresAtMilliseconds:120_000)
        let command=try MemberAdministrationCommand(intent:intent,admission:admission)
        let receipt=try MemberAdministrationReceipt(identity:command.identity,fingerprint:command.fingerprint,outcome:.applied(.removed(membershipRevision:13,roomSequence:20,eventID:.init(uuid:UUID()))),resolvedAtMilliseconds:20_000)
        #expect(receipt.validates(command:command))
        #expect(try JSONDecoder().decode(MemberAdministrationReceipt.self,from:JSONEncoder().encode(receipt))==receipt)
        let stale=try MemberAdministrationReceipt(identity:command.identity,fingerprint:command.fingerprint,outcome:.applied(.removed(membershipRevision:14,roomSequence:20,eventID:.init(uuid:UUID()))),resolvedAtMilliseconds:20_000)
        #expect(!stale.validates(command:command))
        #expect(throws:MemberAdministrationValidationError.invalidReceipt) {
            try MemberAdministrationReceipt(identity:command.identity,fingerprint:command.fingerprint,outcome:.applied(.muted(untilMilliseconds:300_000,membershipRevision:12,roomSequence:20,eventID:.init(uuid:UUID()))),resolvedAtMilliseconds:20_000)
        }
        for kind in [OperationKind.memberMute,.moderatedMemberRemoval] {
            #expect(CommandPolicy.registered(for:kind).firstSubmissionWindowMilliseconds==120_000)
            #expect(CommandPolicy.registered(for:kind).maximumAutomaticAttempts==5)
        }
    }
}
