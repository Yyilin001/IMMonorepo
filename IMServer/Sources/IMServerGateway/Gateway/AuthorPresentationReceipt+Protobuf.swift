import Foundation
import IMCore

extension IMAuthorPresentationReceipt {
    func domain() throws -> AuthorPresentationReceipt {
        guard hasMinimumRemainingMilliseconds, let stream = UUID(uuidString: streamID), let view = UUID(uuidString: viewID),
              (1...AuthorPresentationDelta.maximumEntries).contains(keys.count) else {
            throw GatewaySessionError.unsupportedCommand
        }
        return try .init(streamID: stream, viewID: view,
                         sequence: sequence, keys: keys.map { try $0.domain() },
                         minimumRemainingMilliseconds: Int64(minimumRemainingMilliseconds))
    }
}
