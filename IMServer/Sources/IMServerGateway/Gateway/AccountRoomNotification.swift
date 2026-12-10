import Foundation
import IMCore

/// Account coverage owns only the recovery boundary; room progress is Owner delivery.
enum AccountRoomNotification: Equatable, Sendable {
    case resyncRequired(epoch: UUID)

    func envelope() -> IMEnvelope {
        var envelope = IMEnvelope()
        switch self {
        case .resyncRequired(let epoch):
            envelope.accountRoomResyncRequired.connectionEpoch = epoch.wireBytes
        }
        return envelope
    }
}
