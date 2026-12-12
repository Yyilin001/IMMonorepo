import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

struct BackgroundDownloadRequestTests {
    @Test func delegatedTailRequiresExactRangeResponseBeforeInboxAdmission() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let total = ResourceBlockManifest.blockByteCount + 3
        let interval = try ResourceByteRange(lowerBound: total - 3, upperBound: total - 1)
        let checksum = try ResourceChecksum(value: String(repeating: "a", count: 64))
        let manifest = try ResourceBlockManifest(byteCount: total, checksum: checksum, blockChecksums: [checksum, checksum])
        let expires = Date().addingTimeInterval(60)
        let grant = try ResourceBackgroundDownloadAuthorization(id: UUID(), expectedByteCount: total, checksum: checksum,
            issuedAt: Date(), expiresAt: expires, byteRange: interval, requestGeneration: UUID(), manifestDigest: manifest.digest)
        let target = try ClientMediaTransferTarget(downloadPlan: .init(mode: .httpRangeGet,
            url: #require(URL(string: "https://objects.invalid/opaque?cap=delegated")),
            headers: [.init(name: "x-resource-range-scope", value: "scope")],
            expiresAt: expires, expectedByteCount: 3, byteRange: interval, checksum: checksum,
            backgroundDownloadAuthorization: grant, blockManifest: manifest))
        let request = try BackgroundDownloadRequest.make(target: target)
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=1048576-1048578")
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        #expect(request.value(forHTTPHeaderField: "x-resource-range-scope") == "scope")
        let inbox = ResourceBackgroundDownloadInbox(root: root, sessionID: UUID())
        let mapping = UUID(), origin = try #require(BackgroundResultInbox.originDigest(target.url))
        try inbox.prepare(reservation: UUID(), mapping: mapping, grant: grant, origin: origin)
        try inbox.install(mapping: mapping, identifier: 7)
        let location = root.appending(path: "temporary")
        try Data([1,2,3]).write(to: location)
        for (status, range) in [(200, "bytes 1048576-1048578/1048579"), (206, "bytes 0-2/1048579"),
                                (206, "bytes 1048576-1048578/1048580"), (416, "bytes */1048579")] {
            #expect(throws: (any Error).self) {
                try inbox.receive(location, mapping: mapping, identifier: 7, origin: origin, status: status, contentRange: range)
            }
            #expect(try inbox.permit(mapping).state == .installed(7))
        }
        try inbox.receive(location, mapping: mapping, identifier: 7, origin: origin, status: 206,
                          contentRange: "bytes 1048576-1048578/1048579", contentLength: 3)
        #expect(try inbox.permit(mapping).state == .received(7))
    }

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
