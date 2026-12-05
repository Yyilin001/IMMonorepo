@testable import IMServerApplication
import Foundation
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("group invitation service")
struct GroupInvitationServiceTests {
    @Test("Invitation lifetime policy rejects nonrepresentable integer seconds")
    func policyLifetimeBounds() throws {
        for maximum in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, Double(Int.max), Double(Int.max).nextUp, 0, -1] {
            #expect(throws: GroupInvitationServiceError.invalidRequest) {
                _ = try GroupInvitationPolicy(maximumLifetime: maximum)
            }
        }
        for minimum in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, 0, -1] {
            #expect(throws: GroupInvitationServiceError.invalidRequest) {
                _ = try GroupInvitationPolicy(minimumLifetime: minimum)
            }
        }
        let largest = Double(Int.max).nextDown
        #expect(try GroupInvitationPolicy(maximumLifetime: largest).maximumLifetime == largest)
        #expect(try GroupInvitationPolicy() == .standard)
    }

    @Test("issuer is retry stable, domain scoped, and stores only a digest")
    func issuesRetryStableSecret() throws {
        let issuer = try GroupInviteSecretIssuer(rawKey: Data(repeating: 0x2A, count: 32))
        let actor = try UserID("00000000-0000-0000-0000-000000000101")
        let operation = try GroupInviteOperationID("00000000-0000-0000-0000-000000000102")

        let first = try issuer.secret(actorUserID: actor, operationID: operation)
        let retry = try issuer.secret(actorUserID: actor, operationID: operation)
        let another = try issuer.secret(
            actorUserID: actor,
            operationID: .init("00000000-0000-0000-0000-000000000103")
        )

        #expect(first == retry)
        #expect(first != another)
        #expect(first.description == "<redacted-group-invite-secret>")
        #expect(issuer.digest(first).count == 32)
        #expect(issuer.digest(first) != Data(first.rawValue.utf8))
    }

}
