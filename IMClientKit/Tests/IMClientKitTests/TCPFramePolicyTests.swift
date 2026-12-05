import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("Typed TCP lifecycle policies")
struct TCPFramePolicyTests {
    @Test func directionsAndReplayAreExplicit() throws {
        #expect(TCPFramePolicy.policy(for: .clientHello(.init())) == .handshake)
        #expect(TCPFramePolicy.policy(for: .authenticate(.init())) == .handshake)
        #expect(TCPFramePolicy.policy(for: .syncAck(.init())) == .control)
        #expect(TCPFramePolicy.policy(for: .snapshotAck(.init())) == .control)
        #expect(TCPFramePolicy.policy(for: .setTypingState(.init())) == .ephemeral)
        #expect(TCPFramePolicy.policy(for: .syncPull(.init())) == .read)
        #expect(TCPFramePolicy.policy(for: .recordReadReceipt(.init())) == .mutation)
        #expect(TCPFramePolicy.policy(for: .messageAccepted(.init())) == .serverOnly)
        for policy in [TCPFramePolicy.handshake, .control, .ephemeral, .read, .mutation, .serverOnly] {
            #expect(!policy.permitsAutomaticReplay)
        }
        #expect(throws: TLSFrameConnectionError.unexpectedResponse) {
            try TCPFramePolicy.serverOnly.context(service: "realtime", scoped: nil)
        }
    }
    @Test func domainRecoveryCannotConsumeReservedCapacity() throws {
        let recovery = NetworkWorkContext(service: "realtime", priority: .critical, kind: .authentication,
            orderingKey: "room", isRetry: true)
        let domain = try TCPFramePolicy.mutation.context(service: "realtime", scoped: recovery)
        #expect(domain.kind == .ordinary)
        #expect(domain.isRetry)
        #expect(domain.orderingKey == "room")
        let control = try TCPFramePolicy.control.context(service: "realtime", scoped: recovery)
        #expect(control.kind == .authentication)
        #expect(!control.isRetry)
        #expect(control.orderingKey == nil)
        let typing = try TCPFramePolicy.ephemeral.context(service: "realtime", scoped: recovery)
        #expect(typing.kind == .ordinary)
        #expect(!typing.isRetry)
        #expect(typing.orderingKey == nil)
        var interest = IMAuthorPresentationInterests()
        #expect(TCPFramePolicy.policy(for: .authorPresentationInterests(interest)) == .control)
        interest.keys = [IMProfilePresentationKey()]
        let interestPolicy = TCPFramePolicy.policy(for: .authorPresentationInterests(interest))
        #expect(interestPolicy == .read)
        #expect(try interestPolicy.context(service: "realtime", scoped: recovery).kind == .ordinary)
        #expect(TCPFramePolicy.policy(for: .authorPresentationInterestsReceived(interest)) == .serverOnly)
    }
}
