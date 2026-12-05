import Foundation
import XCTest
@testable import IMCore

final class ApplicationOperationTests: XCTestCase {
    func testFingerprintIsIndependentOfFieldOrderButPreservesSemanticChanges() throws {
        let fields: [OperationFingerprintField] = [.init("nickname", .text("a")), .init("expectedRevision", .unsigned(4))]
        let a = try OperationFingerprint(kind: .profileUpdate, fields: fields)
        XCTAssertEqual(a.digest.map { String(format: "%02x", $0) }.joined(), "1e73f2bb8782e6c6364ac7d43023b1a6d29e50c1b6932e5a123b422674e4102d")
        XCTAssertEqual(a, try OperationFingerprint(kind: .profileUpdate, fields: fields.reversed()))
        XCTAssertNotEqual(a, try OperationFingerprint(kind: .profileUpdate, fields: [.init("nickname", .text("a")), .init("expectedRevision", .unsigned(5))]))
        XCTAssertNotEqual(try OperationFingerprint(kind: .profileUpdate, fields: [.init("x", .absent)]), try OperationFingerprint(kind: .profileUpdate, fields: [.init("x", .text(""))]))
        XCTAssertThrowsError(try OperationFingerprint(kind: .profileUpdate, fields: [.init("x", .text("a")), .init("x", .text("b"))]))
    }
    func testIdentityRejectsAccountAndDomainScopeConfusionIncludingDecode() throws {
        let user = try UserID("u"), other = try UserID("v")
        let identity = try OperationIdentity(accountID: user, scope: .account(user), operation: .profileUpdate(ProfileUpdateOperationID("op")))
        XCTAssertEqual(try JSONDecoder().decode(OperationIdentity.self, from: JSONEncoder().encode(identity)), identity)
        XCTAssertThrowsError(try OperationIdentity(accountID: user, scope: .account(other), operation: identity.operation))
        XCTAssertThrowsError(try OperationIdentity(accountID: user, scope: .room(RoomID("room")), operation: identity.operation))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(identity)) as? [String: Any])
        object["accountID"] = ["rawValue": "v"]
        XCTAssertThrowsError(try JSONDecoder().decode(OperationIdentity.self, from: JSONSerialization.data(withJSONObject: object)))
    }
    func testEveryKindHasPolicyAndDeadlineNeverRejectsAnUnknownResult() {
        for kind in OperationKind.allCases {
            let policy = CommandPolicy.registered(for: kind)
            XCTAssertEqual(policy.kind, kind)
            XCTAssertEqual(policy.maximumAutomaticAttempts, 5)
            XCTAssertEqual(policy.actionAtDeadline(submission: .submissionStarted), .recoverOriginalIdentity)
            XCTAssertEqual(policy.actionAtDeadline(submission: .neverSubmitted), .expireUnsubmitted)
        }
        XCTAssertEqual(AuthenticationPolicy.oneTimeProof.replay, .forbidden)
        XCTAssertEqual(AuthenticationPolicy.credentialOperation.replay, .sameIdentity)
        XCTAssertNil(CommandPolicy.registered(for: .readReceipt).firstSubmissionWindowMilliseconds)
        XCTAssertFalse(OperationExecutionState.awaitingConfirmation.isTerminal)
        XCTAssertFalse(OperationExecutionState.processing.isTerminal)
    }
    func testUnresolvedAndFingerprintConflictNeverProvideAnAuthoritativeOutcome() throws {
        enum Receipt: String, Codable, Sendable { case domainConfirmed }
        XCTAssertNil(OperationRecoveryResult<Receipt>.unresolved.authoritativeOutcome)
        XCTAssertNil(OperationRecoveryResult<Receipt>.fingerprintConflict.authoritativeOutcome)
        XCTAssertEqual(OperationRecoveryResult<Receipt>.committed(.domainConfirmed).authoritativeOutcome, .committed(.domainConfirmed))
        XCTAssertEqual(OperationRecoveryResult<Receipt>.processing(.domainConfirmed, nextQueryAfterMilliseconds: 100).authoritativeOutcome, .processing(.domainConfirmed, nextQueryAfterMilliseconds: 100))
    }
    func testMalformedStoredFingerprintCannotBypassValidation() throws {
        XCTAssertThrowsError(try OperationFingerprint(version: 1, digest: Data(count: 31)))
        let raw = Data("{\"version\":1,\"digest\":\"AA==\"}".utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(OperationFingerprint.self, from: raw))
    }
}
