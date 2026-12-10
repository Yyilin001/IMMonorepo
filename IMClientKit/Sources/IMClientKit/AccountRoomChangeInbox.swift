import Foundation
import IMCore

public enum AccountRoomChange: Equatable, Sendable {
    case resyncRequired(epoch: UUID)
}

public protocol AccountRoomChangeSource: Sendable {
    func nextAccountRoomChange() async throws -> AccountRoomChange
}

public enum AccountRoomChangeError: Error, Equatable, Sendable {
    case invalidNotification, wrongEpoch, notStarted
}

/// Account coverage carries one recovery boundary; room progress uses Owner delivery.
struct AccountRoomChangeInbox: Sendable {
    private enum State: Sendable {
        case idle, active(UUID), pending(UUID), retired(UUID)
    }
    private var state: State = .idle

    var epoch: UUID? {
        switch state {
        case .idle: nil
        case .active(let epoch), .pending(let epoch), .retired(let epoch): epoch
        }
    }

    mutating func begin(epoch raw: Data) throws {
        guard let parsed = try? UUID(wireBytes: raw) else {
            throw AccountRoomChangeError.invalidNotification
        }
        switch state {
        case .idle: break
        case .retired(let previous) where previous != parsed: break
        default: throw AccountRoomChangeError.invalidNotification
        }
        state = .active(parsed)
    }

    mutating func accept(_ reset: IMAccountRoomResyncRequired) throws {
        guard let epoch else { throw AccountRoomChangeError.notStarted }
        guard (try? UUID(wireBytes: reset.connectionEpoch)) == epoch else { throw AccountRoomChangeError.wrongEpoch }
        guard case .active = state else { return }
        state = .pending(epoch)
    }

    mutating func next() -> AccountRoomChange? {
        guard case .pending(let epoch) = state else { return nil }
        state = .retired(epoch)
        return .resyncRequired(epoch: epoch)
    }
}
