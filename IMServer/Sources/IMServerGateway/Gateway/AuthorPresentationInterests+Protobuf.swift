import Foundation
import IMCore

extension IMAuthorPresentationInterests {
    func domain() throws -> AuthorPresentationInterests {
        guard let stream = UUID(uuidString: streamID), let view = UUID(uuidString: viewID),
              keys.count <= AuthorPresentationInterests.maximumAuthors else {
            throw GatewaySessionError.unsupportedCommand
        }
        return try .init(streamID: stream, viewID: view,
                         sequence: sequence, keys: keys.map { try $0.domain() })
    }
}
