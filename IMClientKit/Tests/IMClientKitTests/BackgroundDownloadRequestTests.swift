import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

struct BackgroundDownloadRequestTests {
    @Test(arguments: ["allowed", "foreground-only", "expired", "not-issued"])
    func onlyCurrentlyDelegatedRequestsCanEnterTheSystemSession(mode: String) throws {
        let issued = Date(timeIntervalSince1970: 1_750_000_000), expiry = issued.addingTimeInterval(60)
        let checksum = try ResourceChecksum(value: String(repeating: "a", count: 64))
        let grant = try ResourceBackgroundDownloadAuthorization(id: UUID(), expectedByteCount: 3,
            checksum: checksum, issuedAt: issued, expiresAt: expiry)
        let target = try ClientMediaTransferTarget(downloadPlan: .init(mode: .httpGet,
            url: #require(URL(string: "https://objects.invalid/opaque?cap=delegated")),
            expiresAt: expiry, expectedByteCount: 3, checksum: checksum,
            backgroundDownloadAuthorization: mode == "foreground-only" ? nil : grant))
        let now = mode == "expired" ? expiry : mode == "not-issued" ? issued.addingTimeInterval(-1) : issued
        if mode == "allowed" {
            let request = try BackgroundDownloadRequest.make(target: target, now: now)
            #expect(request.httpMethod == "GET" && request.url == target.url)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil && request.timeoutInterval <= 30)
        } else {
            #expect(throws: BackgroundTransferError.invalidAuthorization) {
                try BackgroundDownloadRequest.make(target: target, now: now)
            }
        }
    }
}
