import Foundation

/// An executable route contract; it grants neither a credential nor replay rights.
public enum HTTPRouteKind: String, Sendable {
    case read, authorityRead, submission, recovery, authenticationProof, credentialRecovery
    case deviceSafety, pushIntent, byteTransfer, operatorOnly
    public var accountTransportAllowed: Bool {
        switch self {
        case .read, .authorityRead, .submission, .recovery, .deviceSafety, .pushIntent: true
        case .authenticationProof, .credentialRecovery, .byteTransfer, .operatorOnly: false
        }
    }
}
public struct HTTPRoutePolicy: Sendable, Equatable {
    public let method: String
    public let path: String
    public let kind: HTTPRouteKind
    public let maximumResponseBytes: Int
    public var permitsAutomaticReplay: Bool { false }
    public var permitsSharedRead: Bool { kind == .read }
    public var requiresAccountScope: Bool { kind.accountTransportAllowed }
    public init(_ method: String, _ path: String, _ kind: HTTPRouteKind, maximumResponseBytes: Int = 1_048_576) {
        self.method = method; self.path = path; self.kind = kind; self.maximumResponseBytes = maximumResponseBytes
    }
}
public enum HTTPRouteRegistry {
    /// No prefix defaults: each added route must have a deliberate contract.
    public static let policies: [HTTPRoutePolicy] = [
        .init("GET", "/api/public-identities/resolve", .authorityRead, maximumResponseBytes: 8192),
        .init("POST", "/api/rooms/*/member-administration/admissions", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/member-administration/submit", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/member-administration/operations/recover", .recovery, maximumResponseBytes: 65_536),

        .init("POST", "/api/rooms/*/membership/admissions", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/membership/submit", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/membership/operations/recover", .recovery, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/group-capability-operations/admissions", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/group-capability-operations/submit", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/group-capability-operations/operations/recover", .recovery, maximumResponseBytes: 65_536),
        .init("GET", "/api/rooms/*/messages/*/pin-baseline", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/group-creation-operations/begin", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/group-creation-operations/append", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/group-creation-operations/finalize", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/group-creation-operations/operations/recover", .recovery, maximumResponseBytes: 65_536),
        .init("GET", "/api/social/targets/*/baseline", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/social/operations/submit", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/social/operations/recover", .recovery, maximumResponseBytes: 65_536),
        .init("PUT", "/api/me/favorites/*", .submission, maximumResponseBytes: 262144),
        .init("DELETE", "/api/me/favorites/*", .submission, maximumResponseBytes: 1024),
        .init("GET", "/api/me/favorites/*", .authorityRead, maximumResponseBytes: 262144),
        .init("GET", "/api/me/favorites", .authorityRead, maximumResponseBytes: 16777216),
        .init("GET", "/api/account-preferences/*/baseline", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/account-preferences/operations/submit", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/account-preferences/operations/recover", .recovery, maximumResponseBytes: 65_536),
        .init("POST", "/api/direct-room-operations/submit", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/direct-room-operations/operations/recover", .recovery, maximumResponseBytes: 65_536),
        .init("GET", "/api/rooms/*/messages/*/moderation-baseline", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/message-moderation-operations/admissions", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/message-moderation-operations/submit", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/message-moderation-operations/operations/recover", .recovery, maximumResponseBytes: 65_536),
        .init("GET", "/api/devices", .read),
        .init("POST", "/api/devices/revoke-current", .deviceSafety),
        .init("GET", "/api/devices/revocation-baseline", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/devices/remote-revocations/submit", .deviceSafety, maximumResponseBytes: 65_536),
        .init("POST", "/api/devices/remote-revocations/operations/recover", .deviceSafety, maximumResponseBytes: 65_536),
        .init("POST", "/api/device-credentials", .authenticationProof),
        .init("POST", "/api/device-credentials/refresh", .credentialRecovery),
        .init("POST", "/api/device-credentials/revoke", .credentialRecovery),
        .init("POST", "/api/device-credentials/cancel-registration", .credentialRecovery),
        .init("POST", "/api/account-auth/password/register", .authenticationProof),
        .init("POST", "/api/account-auth/password/assertion", .authenticationProof),
        .init("POST", "/api/account-auth/password/change", .authenticationProof),
        .init("POST", "/api/account-auth/password/recovery-code", .authenticationProof),
        .init("POST", "/api/account-auth/password/recover", .authenticationProof),
        .init("GET", "/api/profile/me", .read),
        .init("PUT", "/api/profile/me", .submission),
        .init("POST", "/api/profile/me/operations/recover", .recovery),
        .init("POST", "/api/profile-presentations/batch", .authorityRead, maximumResponseBytes: 2097152),
        .init("GET", "/api/profile-presentations/contact-aliases", .read),
        .init("GET", "/api/profile-presentations/contact-aliases/*", .read, maximumResponseBytes: 65536),
        .init("PUT", "/api/profile-presentations/contact-aliases/*", .submission, maximumResponseBytes: 65536),
        .init("POST", "/api/profile-presentations/contact-aliases/*/operations/recover", .recovery, maximumResponseBytes: 65536),
        .init("GET", "/api/profile-presentations/groups/*/nicknames", .authorityRead, maximumResponseBytes: 262144),
        .init("GET", "/api/profile-presentations/groups/*/nickname", .read, maximumResponseBytes: 65536),
        .init("PUT", "/api/profile-presentations/groups/*/nickname", .submission, maximumResponseBytes: 65536),
        .init("POST", "/api/profile-presentations/groups/*/nickname/operations/recover", .recovery, maximumResponseBytes: 65536),
        .init("GET", "/api/rooms/*/invitation-operations/baseline", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/invitation-operations/admissions", .authorityRead, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/invitation-operations/submit", .submission, maximumResponseBytes: 65_536),
        .init("POST", "/api/rooms/*/invitation-operations/operations/recover", .recovery, maximumResponseBytes: 65_536),
        .init("GET", "/api/group-invites", .read),
        .init("POST", "/api/group-invites/preview", .authorityRead),
        .init("GET", "/api/group-join-requests", .read),
        .init("GET", "/api/rooms/*/avatar", .authorityRead, maximumResponseBytes: 65536),
        .init("POST", "/api/rooms/*/avatar", .submission, maximumResponseBytes: 16384),
        .init("POST", "/api/rooms/*/avatar/recovery", .recovery, maximumResponseBytes: 16384),
        .init("POST", "/api/rooms/*/message-mutations/edit", .submission, maximumResponseBytes: 65536),
        .init("POST", "/api/rooms/*/message-mutations/withdraw", .submission, maximumResponseBytes: 65536),
        .init("POST", "/api/rooms/*/message-mutations/operations/recover", .recovery, maximumResponseBytes: 65536),
        .init("POST", "/api/rooms/*/read-receipts/operations/recover", .recovery, maximumResponseBytes: 65536),
        .init("POST", "/api/rooms/*/personal-preferences/operations/recover", .recovery),
        .init("POST", "/api/forward-plans/submit", .submission),
        .init("POST", "/api/forward-plans/operations/recover", .recovery),
        .init("GET", "/api/resource-capabilities", .read),
        .init("POST", "/api/rooms/*/resources/query", .authorityRead, maximumResponseBytes: 524288),
        .init("POST", "/api/resource-uploads", .submission, maximumResponseBytes: 524288),
        .init("POST", "/api/resource-uploads/previews", .submission, maximumResponseBytes: 524288),
        .init("POST", "/api/resource-uploads/status", .recovery, maximumResponseBytes: 524288),
        .init("POST", "/api/resource-uploads/targets", .authorityRead, maximumResponseBytes: 524288),
        .init("POST", "/api/resource-uploads/finalize", .submission, maximumResponseBytes: 524288),
        .init("POST", "/api/resource-uploads/cancel", .recovery, maximumResponseBytes: 524288),
        .init("POST", "/api/resource-imports", .submission, maximumResponseBytes: 65536),
        .init("POST", "/api/resource-imports/status", .recovery, maximumResponseBytes: 65536),
        .init("POST", "/api/resource-imports/cancel", .recovery, maximumResponseBytes: 65536),
        .init("GET", "/api/resource-downloads/*", .authorityRead),
        .init("GET", "/api/resource-bytes/*", .byteTransfer),
        .init("PUT", "/api/resource-bytes/upload/*", .byteTransfer),
        .init("GET", "/api/resource-bytes/download/*", .byteTransfer),
        .init("PUT", "/api/push-endpoint", .pushIntent, maximumResponseBytes: 1_024),
        .init("DELETE", "/api/push-endpoint", .pushIntent, maximumResponseBytes: 1_024),
        .init("GET", "/api/push-endpoint/session", .pushIntent, maximumResponseBytes: 1_024),
        .init("POST", "/api/push-endpoint/session", .pushIntent, maximumResponseBytes: 1_024),
        .init("PUT", "/api/push-endpoint/intent", .pushIntent, maximumResponseBytes: 1_024),
        .init("POST", "/api/push-notifications/resolve", .credentialRecovery, maximumResponseBytes: 16_384),
        .init("POST", "/internal/api/accounts/disable", .operatorOnly),
        .init("POST", "/internal/api/device-snapshots/reset", .operatorOnly),
        .init("POST", "/internal/api/durable-work/replay", .operatorOnly),
        .init("POST", "/internal/api/durable-work/replay-event", .operatorOnly),
        .init("POST", "/internal/api/forward-work/replay", .operatorOnly)
    ]
    public static func policy(method: String, path: String) -> HTTPRoutePolicy? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard path.hasPrefix("/"), !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }) else { return nil }
        return policies.first {
            let pattern = $0.path.split(separator: "/").map(String.init)
            return $0.method == method.uppercased() && pattern.count == parts.count
                && zip(pattern, parts).allSatisfy { $0 == "*" || $0 == $1 }
        }
    }
}
