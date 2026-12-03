import Foundation
import IMV2Core
import IMV2ClientRuntime

actor SharedMediaResolver: V2ClientMediaDownloadTargetResolver {
    let reader: V2HTTPMediaDownloadTargetResolver
    var previewDeadlines: [MediaID: ContinuousClock.Instant] = [:]
    private var accountGrant: (MediaID, ContinuousClock.Instant)?
    func accountDeadline(for media: MediaID) -> ContinuousClock.Instant? { accountGrant?.0 == media ? accountGrant?.1 : nil }
    init(base: URL, http: V2SessionHTTPAuthorization) throws { reader = try .init(endpoint: base.appendingPathComponent("v2/media"), credentials: http, transport: http) }
    func resolveDownloadTarget(mediaID: MediaID, message: V2MediaMessageLocation?) async throws -> V2ClientMediaTransferTarget {
        let target = try await reader.resolveDownloadTarget(mediaID: mediaID, message: message)
        // Room attachments retain the mobile chat limit. Account resources stream directly to disk.
        guard target.expectedByteCount >= 0, message == nil || target.expectedByteCount <= 33_554_432 else { throw SharedFailure.invalidInput }
        if message == nil { accountGrant = (mediaID, .now.advanced(by: .seconds(max(0, target.expiresAt.timeIntervalSinceNow)))) }
        return target
    }
    func resolveImagePreviewTarget(mediaID: MediaID, message: V2MediaMessageLocation, size: V2MediaImagePreviewSize) async throws -> V2ClientMediaTransferTarget {
        let target = try await reader.resolveImagePreviewTarget(mediaID: mediaID, message: message, size: size)
        guard (1...2_097_152).contains(target.expectedByteCount) else { throw SharedFailure.invalidInput }
        previewDeadlines = previewDeadlines.filter { $0.value > .now }
        guard previewDeadlines[mediaID] != nil || previewDeadlines.count < 256 else { throw SharedFailure.busy }
        previewDeadlines[mediaID] = .now.advanced(by: .seconds(max(0, target.expiresAt.timeIntervalSinceNow)))
        return target
    }
}
