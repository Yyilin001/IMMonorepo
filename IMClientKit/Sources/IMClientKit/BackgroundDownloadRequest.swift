import Foundation
import IMCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The request exists only in memory until transferred to the OS. Business journals
/// retain the grant ID and immutable byte facts, never this URL or its headers.
package enum BackgroundDownloadRequest {
    package static func make(target: ClientMediaTransferTarget, now: Date = Date()) throws -> URLRequest {
        try validate(target: target, now: now)
        var request = URLRequest(url: target.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: min(30, target.expiresAt.timeIntervalSince(now)))
        try target.networkConstraints.apply(to: &request)
        request.httpMethod = "GET"
        for (name, value) in target.headers { request.setValue(value, forHTTPHeaderField: name) }
        if let range = target.byteRange {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        return request
    }

    /// The session driver applies its platform's network policy when creating the task.
    static func validate(target: ClientMediaTransferTarget, now: Date = Date()) throws {
        guard let grant = target.backgroundDownloadAuthorization,
              grant.checksum == target.checksum, grant.byteRange == target.byteRange,
              (grant.byteRange?.byteCount ?? grant.expectedByteCount) == target.expectedByteCount,
              target.expiresAt > now,
              Double(grant.issuedAtMilliseconds) <= now.timeIntervalSince1970 * 1_000,
              target.url.scheme?.lowercased() == "https", target.url.host != nil,
              target.url.user == nil, target.url.password == nil, target.url.fragment == nil,
              !target.headers.keys.contains(where: { $0.lowercased() == "authorization" || $0.lowercased() == "cookie" })
        else { throw BackgroundTransferError.invalidAuthorization }
        if let range = grant.byteRange {
            guard let manifest = target.blockManifest, manifest.containsWholeBlocks(range),
                  manifest.byteCount == grant.expectedByteCount, manifest.digest == grant.manifestDigest,
                  grant.requestGeneration != nil else { throw BackgroundTransferError.invalidAuthorization }
        }
    }
}
