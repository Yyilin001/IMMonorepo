@testable import IMServerApplication
@testable import IMServerContracts
import IMServerHTTP
import Foundation
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("authenticated media edge")
struct MediaEdgeDownloadServiceTests {
    @Test func previewSelectionRequiresMessageScopeAndNeverFallsBackToOriginal() async throws {
        let media = MediaID(uuid: UUID()), room = RoomID(uuid: UUID()), message = MessageID(uuid: UUID())
        let resolver = PreviewOnlyEdgeResolver()
        let handler = MediaEdgeHTTPHandler(resolver: resolver)
        let output = try await handler.downloadTarget(actorUserID: .init("actor"), deviceID: .init("device"),
            rawMediaID: media.rawValue, rawRoomID: room.rawValue, rawMessageID: message.rawValue, rawImageSize: "320")
        #expect(output.preview?.key.resource == .init(home: .room(room), mediaID: media))
        #expect(output.plan.expectedByteCount == 3)
        await #expect(throws: MediaEdgeHTTPHandlerError.invalidMessageLocation) {
            try await handler.downloadTarget(actorUserID: .init("actor"), deviceID: .init("device"), rawMediaID: media.rawValue, rawImageSize: "320")
        }
        await #expect(throws: MediaEdgeHTTPHandlerError.invalidMessageLocation) {
            try await handler.downloadTarget(actorUserID: .init("actor"), deviceID: .init("device"), rawMediaID: media.rawValue,
                rawRoomID: room.rawValue, rawMessageID: message.rawValue, rawImageSize: "999999")
        }
        #expect(await resolver.originalCalls == 0)
        #expect(await resolver.previewCalls == 1)
    }

    @Test func favoriteIDIsExclusiveAndCheckedBeforeAndAfterSigning() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let store = EdgeMediaStore()
        let target = try resourceDownloadTestPlan(url: #require(URL(string: "https://media.invalid/object")), expiresAt: now.addingTimeInterval(20))
        let handler = MediaEdgeHTTPHandler(edge: .init(store: store, provider: EdgeProvider(target: target),
            downloadLimits: try .init(grantLifetime: 30), now: { now }))
        let id = UUID()
        for invalid in ["", "invalid", id.uuidString + " "] {
            await #expect(throws: MediaEdgeHTTPHandlerError.invalidMessageLocation) {
                try await handler.downloadTarget(actorUserID: .init("user"), deviceID: .init("device"), rawMediaID: "media",
                    rawFavoriteID: invalid)
            }
        }
        await #expect(throws: MediaEdgeHTTPHandlerError.invalidMessageLocation) {
            try await handler.downloadTarget(actorUserID: .init("user"), deviceID: .init("device"), rawMediaID: "media",
                rawRoomID: UUID().uuidString, rawMessageID: UUID().uuidString, rawFavoriteID: id.uuidString)
        }
        let result = try await handler.downloadTarget(actorUserID: .init("user"), deviceID: .init("device"),
            rawMediaID: "media", rawFavoriteID: id.uuidString)
        #expect(result.plan == target)
        #expect(await store.favorites == [id, id])
        #expect(await store.requestedMedia().isEmpty)
    }

    @Test("edge checks visibility before and after provider signing and returns only the bounded target")
    func issuesTargetForAuthenticatedDevice() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let mediaID = try MediaID("media")
        let store = EdgeMediaStore()
        let target = try resourceDownloadTestPlan(url: try #require(URL(string: "https://media.invalid/object")), expiresAt: now.addingTimeInterval(20))
        let edge = MediaEdgeDownloadService(
            store: store,
            provider: EdgeProvider(target: target),
            downloadLimits: try .init(grantLifetime: 30),
            now: { now }
        )

        #expect(try await edge.downloadTarget(actorUserID: .init("user"), deviceID: .init("device"), mediaID: mediaID) == target)
        #expect(await store.requestedMedia() == [mediaID, mediaID])
    }

    @Test("HTTP handler validates the path ID and returns only the short-lived target envelope")
    func handlerBuildsEphemeralEnvelope() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let store = EdgeMediaStore()
        let target = try resourceDownloadTestPlan(
            url: try #require(URL(string: "https://media.invalid/object")),
            headers: ["x-oss-meta-provider": "opaque"],
            expiresAt: now.addingTimeInterval(20),
            expectedByteCount: 42
        )
        let edge = MediaEdgeDownloadService(
            store: store,
            provider: EdgeProvider(target: target),
            downloadLimits: try .init(grantLifetime: 30),
            now: { now }
        )
        let handler = MediaEdgeHTTPHandler(edge: edge)

        let response = try await handler.downloadTarget(actorUserID: .init("user"), deviceID: .init("device"), rawMediaID: "media")

        #expect(response.plan.url.absoluteString == "https://media.invalid/object")
        #expect(response.plan.headers == [try .init(name: "x-oss-meta-provider", value: "opaque")])
        #expect(response.plan.expectedByteCount == 42)
        #expect(response.plan.expiresAtUnixMilliseconds == 1_750_000_020_000)
        await #expect(throws: MediaEdgeHTTPHandlerError.invalidMediaID) {
            _ = try await handler.downloadTarget(actorUserID: .init("user"), deviceID: .init("device"), rawMediaID: " ")
        }
    }
}

private actor EdgeMediaStore: FavoriteMediaAuthorizing {
    private(set) var favorites: [UUID] = []
    func authorizeFavorite(requesterUserID _: UserID, deviceID _: DeviceID, favoriteID: UUID, mediaID _: MediaID) {
        favorites.append(favoriteID)
    }
    private var downloads: [MediaID] = []
    func authorizeDownload(requesterUserID _: UserID, deviceID _: DeviceID, mediaID: MediaID) { downloads.append(mediaID) }
    func requestedMedia() -> [MediaID] { downloads }
}

private struct EdgeProvider: MediaObjectProvider {
    let target: ResourceTransferPlan
    func issueDownloadTarget(mediaID _: MediaID, expiresAt _: Date) -> ResourceTransferPlan { target }
}

private actor PreviewOnlyEdgeResolver: MediaDownloadTargetResolving {
    var originalCalls = 0
    var previewCalls = 0
    func downloadTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation?) throws -> ResourceTransferPlan {
        originalCalls += 1; throw MediaStoreError.downloadNotAuthorized
    }
    func imagePreviewTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize) throws -> MediaDownloadTargetEnvelope {
        previewCalls += 1
        let digest = try ResourceChecksum(value: String(repeating: "a", count: 64))
        let variant = try ResourceVariantDescriptor(key: .init(resource: .init(home: .room(message.roomID), mediaID: mediaID),
            rendition: .derived(id: .init(uuid: UUID()), version: .init(1))), checksum: digest, byteCount: 3)
        let plan = try ResourceTransferPlan(mode: .httpGet, url: URL(string: "https://objects.invalid/preview")!,
            expiresAt: .distantFuture, expectedByteCount: 3, checksum: digest)
        return try .init(plan: plan, preview: variant)
    }
}

/// Metadata-only provider fixture. Byte-transfer tests use the digest of their actual bytes.
func resourceDownloadTestPlan(url: URL, headers: [String: String] = [:], expiresAt: Date,
                              expectedByteCount: Int64 = 42) throws -> ResourceTransferPlan {
    try .init(mode: .httpGet, url: url,
              headers: headers.map { try .init(name: $0.key, value: $0.value) },
              expiresAt: expiresAt, expectedByteCount: expectedByteCount,
              checksum: .init(value: String(repeating: "a", count: 64)))
}
