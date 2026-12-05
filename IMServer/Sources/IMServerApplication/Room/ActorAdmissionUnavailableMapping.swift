import IMActorContracts
import IMCore

public extension ActorAdmissionUnavailableWire {
    init(_ value: CommandAdmissionUnavailableReason) {
        switch value {
        case .missingShardLease: self = .missingShardLease
        case .expiredShardLease: self = .expiredShardLease
        }
    }

    func toDomain() -> CommandAdmissionUnavailableReason {
        switch self {
        case .missingShardLease: .missingShardLease
        case .expiredShardLease: .expiredShardLease
        }
    }
}
