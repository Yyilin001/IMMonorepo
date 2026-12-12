import Foundation
import IMCore
import Testing

@Suite("Supplier-independent resource contracts")
struct ResourceContractTests {
    @Test func clientDimensionsAreBoundedTypedDeclarations() throws {
        let size = try ResourcePixelDimensions(width: 1536, height: 2048)
        let request = try ResourceUploadRequest(operationID: .init("op"), mediaID: .init("media"),
            usage: .messageAttachment(.init("room")), contentType: "image/jpeg", byteCount: 128,
            checksum: checksum, clientImageDimensions: size)
        let encoded = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(ResourceUploadRequest.self, from: encoded) == request)
        let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect((fields["clientImageDimensions"] as? [String: Int]) == ["width": 1536, "height": 2048])
        #expect(fields["pixelWidth"] == nil && fields["resourceDescriptor"] == nil)
        #expect(throws: ResourceValidationError.invalidUploadRequest) {
            try ResourceUploadRequest(operationID: .init("op"), mediaID: .init("media"), usage: .messageAttachment(.init("room")),
                contentType: "text/plain", byteCount: 128, checksum: checksum, clientImageDimensions: size)
        }
        for json in ["{\"width\":0,\"height\":1}", "{\"width\":1}", "{\"width\":10000,\"height\":10000}", "{\"width\":9223372036854775807,\"height\":1}"] {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(ResourcePixelDimensions.self, from: Data(json.utf8)) }
        }
    }

    @Test func clientVideoMetadataAndPosterAreValidatedAndRoundTrip() throws {
        let size = try ResourcePixelDimensions(width: 18, height: 32)
        // Small grayscale JPEGs encoded from 9x16 and 18x32 source rasters.
        let small = try #require(Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAAQAAkBAREA/8QAFQABAQAAAAAAAAAAAAAAAAAAAAX/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/9oACAEBAAA/AKAD/9k="))
        let large = try #require(Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAAgABIBAREA/8QAFQABAQAAAAAAAAAAAAAAAAAAAAX/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/9oACAEBAAA/AKAAAAP/2Q=="))
        let previews = try ResourceClientPreviews(thumbnailJPEG: small, posterJPEG: large)
        #expect(previews.posterDimensions == size)
        #expect(previews.thumbnailDimensions.width == 9)
        let request = try ResourceUploadRequest(
            operationID: .init("op-video"),
            mediaID: .init("media-video"),
            usage: .messageAttachment(.init("room")),
            contentType: "video/mp4",
            byteCount: 4096,
            checksum: checksum,
            clientImageDimensions: size,
            clientDurationMilliseconds: 15_400,
            clientPreviews: previews
        )
        let encoded = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(ResourceUploadRequest.self, from: encoded) == request)

        // Image message attachments also accept client-generated JPEG previews.
        let imageRequest = try ResourceUploadRequest(
            operationID: .init("op-image"),
            mediaID: .init("media-image"),
            usage: .messageAttachment(.init("room")),
            contentType: "image/jpeg",
            byteCount: 2048,
            checksum: checksum,
            clientImageDimensions: size,
            clientPreviews: previews
        )
        #expect(try JSONDecoder().decode(ResourceUploadRequest.self, from: JSONEncoder().encode(imageRequest)) == imageRequest)

        // Both variants belong to the same image or video message attachment.
        #expect(throws: ResourceValidationError.invalidUploadRequest) {
            try ResourceUploadRequest(
                operationID: .init("op"), mediaID: .init("media"),
                usage: .userAvatar, contentType: "image/jpeg",
                byteCount: 128, checksum: checksum, clientPreviews: previews
            )
        }
        #expect(throws: ResourceValidationError.invalidUploadRequest) {
            try ResourceUploadRequest(
                operationID: .init("op"), mediaID: .init("media"),
                usage: .messageAttachment(.init("room")), contentType: "text/plain",
                byteCount: 128, checksum: checksum, clientPreviews: previews
            )
        }
        for invalid in [Data([0xff, 0xd8, 0xff, 0xd9]), large.dropLast(2), Data(repeating: 0, count: ResourceClientPreviews.maximumPosterBytes + 1)] {
            #expect(throws: ResourceValidationError.invalidUploadRequest) {
                try ResourceClientPreviews(thumbnailJPEG: small, posterJPEG: invalid)
            }
        }
        #expect(throws: ResourceValidationError.invalidUploadRequest) {
            try ResourceClientPreviews(thumbnailJPEG: large, posterJPEG: small)
        }
        #expect(throws: ResourceValidationError.invalidUploadRequest) {
            try ResourceUploadRequest(operationID: .init("op"), mediaID: .init("media"),
                usage: .messageAttachment(.init("room")), contentType: "image/jpeg",
                byteCount: 128, checksum: checksum, clientImageDimensions: .init(width: 32, height: 18),
                clientPreviews: previews)
        }
        var fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields["clientPreviews"] = ["posterJPEG": large.base64EncodedString(), "thumbnailJPEG": "////"]
        let corrupted = try JSONSerialization.data(withJSONObject: fields)
        #expect(throws: ResourceValidationError.invalidUploadRequest) {
            try JSONDecoder().decode(ResourceUploadRequest.self, from: corrupted)
        }
        // Duration must be in bounds and only on video/* or audio/*.
        #expect(throws: ResourceValidationError.invalidUploadRequest) {
            try ResourceUploadRequest(
                operationID: .init("op"), mediaID: .init("media"),
                usage: .messageAttachment(.init("room")), contentType: "video/mp4",
                byteCount: 128, checksum: checksum, clientDurationMilliseconds: 0
            )
        }
        #expect(throws: ResourceValidationError.invalidUploadRequest) {
            try ResourceUploadRequest(
                operationID: .init("op"), mediaID: .init("media"),
                usage: .messageAttachment(.init("room")), contentType: "image/jpeg",
                byteCount: 128, checksum: checksum, clientDurationMilliseconds: 1000
            )
        }
    }
    @Test func wholeBackgroundPutBindsExactBytesAndRejectsPartOrLegacyScope() throws {
        let issued = Date(), expiry = issued.addingTimeInterval(600)
        let hash = try ResourceChecksum(value: String(repeating: "a", count: 64))
        let grant = try ResourceBackgroundAuthorization(id: UUID(), sessionID: .init(uuid: UUID()), generation: 1,
            mediaID: .init(uuid: UUID()), scope: .whole(byteCount: 9 * 1_024 * 1_024, checksum: hash), issuedAt: issued, expiresAt: expiry)
        let plan = try ResourceTransferPlan(mode: .httpPut, url: #require(URL(string: "https://objects.invalid/object")),
            expiresAt: expiry, expectedByteCount: 9 * 1_024 * 1_024, checksum: hash, backgroundAuthorization: grant)
        #expect(try JSONDecoder().decode(ResourceTransferPlan.self, from: JSONEncoder().encode(plan)) == plan)
        #expect(grant.partNumber == nil)
        #expect(throws: ResourceValidationError.invalidTransferPlan) {
            try ResourceTransferPlan(mode: .httpPut, url: plan.url, expiresAt: expiry,
                expectedByteCount: plan.expectedByteCount - 1, checksum: hash, backgroundAuthorization: grant)
        }
        #expect(throws: ResourceValidationError.invalidTransferPlan) {
            try ResourceTransferPlan(mode: .httpPartPut, url: plan.url, expiresAt: expiry,
                expectedByteCount: 4, byteRange: .init(lowerBound: 0, upperBound: 3), partNumber: 1, backgroundAuthorization: grant)
        }
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(grant)) as? [String: Any])
        old.removeValue(forKey: "scope"); old["partNumber"] = 1
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(ResourceBackgroundAuthorization.self, from: JSONSerialization.data(withJSONObject: old))
        }
        #expect(throws: ResourceValidationError.invalidUploadRequest) {
            try ResourceCapabilities(version: 1, uploadModes: [.httpPut], maximumBytes: 4,
                allowedUsages: [.messageAttachment], maximumParts: 0, backgroundTransfer: true)
        }
    }

    private let expiry = Date(timeIntervalSince1970: 2_000_000_000)
    private var checksum: ResourceChecksum { get throws { try .init(value: String(repeating: "a", count: 64)) } }

    @Test("review and membership scopes are distinct even for the same room")
    func reviewContextBudget() throws {
        let user = UserID(uuid: UUID())
        let rooms = (0..<4).map { _ in RoomID(uuid: UUID()) }
        let keys = rooms.flatMap { room in [
            ProfileViewLookupKey(userID: user, context: .room(room)),
            ProfileViewLookupKey(userID: user, context: .groupJoinReview(room))
        ] }
        let request = try ProfilePresentationBatchRequest(keys: keys)
        #expect(try JSONDecoder().decode(ProfilePresentationBatchRequest.self, from: JSONEncoder().encode(request)) == request)
        #expect(throws: ResourceValidationError.invalidPresentationLease) {
            try ProfilePresentationBatchRequest(keys: keys + [.init(userID: user, context: .directConversation)])
        }
        #expect(keys[0] != keys[1] && keys[1].context.authorizationRoomID == rooms[0])
    }

    @Test("resolved direct-conversation contexts count toward the room fanout budget")
    func directContextBudget() throws {
        let keys = try (0..<9).map { ProfileViewLookupKey(userID: try .init("user\($0)"), context: .directConversation) }
        #expect(throws: ResourceValidationError.invalidPresentationLease) { try ProfilePresentationBatchRequest(keys: keys) }
        #expect(try ProfilePresentationBatchRequest(keys: Array(keys.prefix(8))).keys.count == 8)
        let relationshipKeys = keys.map { ProfileViewLookupKey(userID: $0.userID, context: .relationship) }
        #expect(try ProfilePresentationBatchRequest(keys: relationshipKeys).keys.count == 9)
    }

    @Test("cross-home import retains authorized source context and cannot reuse the source identity")
    func importContracts() throws {
        let source = ResourceImportSource.message(location: try .init(roomID: .init("room-a"), messageID: .init("message")),
                                                   mediaID: try .init("source"), variantID: nil)
        let request = try ResourceImportRequest(operationID: .init("import"), source: source,
            targetUsage: .messageAttachment(.init("room-b")), targetMediaID: .init("copy"))
        #expect(try JSONDecoder().decode(ResourceImportRequest.self, from: JSONEncoder().encode(request)) == request)
        #expect(throws: ResourceValidationError.invalidDescriptor) {
            try ResourceImportRequest(operationID: request.operationID, source: source,
                targetUsage: request.targetUsage, targetMediaID: source.mediaID)
        }
        let locator = ResourceImportLocator(home: try .room(.init("room-b")), operationID: request.operationID)
        let ready = try ResourceImportStatus(locator: locator, mediaID: request.targetMediaID, state: .ready, bindableUntil: expiry)
        #expect(try JSONDecoder().decode(ResourceImportStatus.self, from: JSONEncoder().encode(ready)) == ready)
        let malformed = try replacing(JSONEncoder().encode(ready), key: "state", value: "cancelled")
        #expect(throws: (any Error).self) { try JSONDecoder().decode(ResourceImportStatus.self, from: malformed) }
    }

    @Test("home derives from authenticated actor for avatars and the explicit room for attachments")
    func homeAndRequestRoundTrip() throws {
        let actor = try UserID("actor"), room = try RoomID("room")
        #expect(ResourceUsage.userAvatar.home(actorUserID: actor) == .account(actor))
        #expect(ResourceUsage.messageAttachment(room).home(actorUserID: actor) == .room(room))
        let request = try ResourceUploadRequest(operationID: .init("op"), mediaID: .init("media"),
            usage: .messageAttachment(room), contentType: "image/png", byteCount: 128, checksum: checksum)
        #expect(try JSONDecoder().decode(ResourceUploadRequest.self, from: JSONEncoder().encode(request)) == request)
        let encoded = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        #expect(!encoded.contains("https"))
        #expect(!encoded.contains("storageBinding"))
    }

    @Test("upload decoding cannot bypass size, MIME, checksum or negotiated mode validation")
    func uploadDecodeValidation() throws {
        let request = try ResourceUploadRequest(operationID: .init("op"), mediaID: .init("media"),
            usage: .userAvatar, contentType: "image/png", byteCount: 128, checksum: checksum)
        let data = try JSONEncoder().encode(request)
        for change: (String, Any) in [("byteCount", -1), ("contentType", "Image/PNG"), ("clientModes", ["http_get"]), ("clientModes", [])] {
            let mutated = try replacing(data, key: change.0, value: change.1)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(ResourceUploadRequest.self, from: mutated) }
        }
        #expect(throws: ResourceValidationError.invalidChecksum) { try ResourceChecksum(value: "ETag") }
        #expect(throws: ResourceValidationError.invalidChecksum) { try ResourceChecksum(value: String(repeating: "A", count: 64)) }
    }

    @Test("transfer methods are derived and HTTPS plans reject credentialed URLs and duplicate headers")
    func transferTargetValidation() throws {
        let plan = try ResourceTransferPlan(mode: .httpPut, url: #require(URL(string: "https://objects.invalid/upload")),
            expiresAt: expiry, expectedByteCount: 128, checksum: checksum)
        #expect(plan.httpMethod == "PUT")
        #expect(try JSONDecoder().decode(ResourceTransferPlan.self, from: JSONEncoder().encode(plan)) == plan)
        for url in ["http://objects.invalid/object", "https://user:password@objects.invalid/object", "https://objects.invalid/object#fragment"] {
            let mutated = try replacing(JSONEncoder().encode(plan), key: "url", value: url)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(ResourceTransferPlan.self, from: mutated) }
        }
        #expect(throws: ResourceValidationError.invalidTransferPlan) {
            try ResourceTransferPlan(mode: .httpGet, url: plan.url,
                headers: [.init(name: "Digest", value: "one"), .init(name: "digest", value: "two")],
                expiresAt: expiry, expectedByteCount: 128)
        }
    }

    @Test("generic header validation denies request smuggling without a cloud-prefix allow list")
    func headerValidation() throws {
        for name in ["Host", "Cookie", "Proxy-Authorization", "Content-Length", "Transfer-Encoding", "Connection", "Range", "x-forwarded-host", "Bad\r\nHeader"] {
            #expect(throws: ResourceValidationError.invalidTransferHeader) {
                try ResourceTransferHeader(name: name, value: "value", kind: .objectCapability)
            }
        }
        #expect(throws: ResourceValidationError.invalidTransferHeader) {
            try ResourceTransferHeader(name: "Authorization", value: "token", kind: .content)
        }
        let header = try ResourceTransferHeader(name: "X-Independent-Signature", value: "short-object-token", kind: .objectCapability)
        #expect(header.name == "X-Independent-Signature")
        let mutated = try replacing(JSONEncoder().encode(header), key: "value", value: "one\r\nInjected: true")
        #expect(throws: (any Error).self) { try JSONDecoder().decode(ResourceTransferHeader.self, from: mutated) }
    }

    @Test("part and Range plans have exact lengths and cannot overflow")
    func rangesAndForms() throws {
        #expect(throws: ResourceValidationError.invalidByteRange) {
            try ResourceByteRange(lowerBound: 0, upperBound: Int64.max)
        }
        let range = try ResourceByteRange(lowerBound: 100, upperBound: 199)
        let url = try #require(URL(string: "https://objects.invalid/object"))
        let part = try ResourceTransferPlan(mode: .httpPartPut, url: url, expiresAt: expiry,
            expectedByteCount: 100, byteRange: range, partNumber: 2)
        #expect(part.byteRange?.byteCount == 100)
        #expect(throws: ResourceValidationError.invalidTransferPlan) {
            try ResourceTransferPlan(mode: .httpRangeGet, url: url, expiresAt: expiry, expectedByteCount: 101, byteRange: range)
        }
        #expect(throws: ResourceValidationError.invalidTransferPlan) {
            try ResourceTransferPlan(mode: .httpFormPost, url: url, formFields: ["file": "collision"],
                formFileField: "file", expiresAt: expiry, expectedByteCount: 100)
        }
        let form = try ResourceTransferPlan(mode: .httpFormPost, url: url, formFields: ["policy": "opaque"],
            formFileField: "file", expiresAt: expiry, expectedByteCount: 100)
        #expect(form.httpMethod == "POST")
    }

    @Test("ready requires a completed upload and a bind deadline; cancelled sessions cannot masquerade as ready")
    func uploadSessionStates() throws {
        let locator = ResourceUploadLocator(home: .account(try .init("actor")), sessionID: try .init("session"))
        let ready = try ResourceUploadSession(locator: locator, mediaID: .init("media"), generation: 1,
            state: .completed, resourceState: .ready, expiresAt: expiry, bindableUntil: expiry)
        #expect(try JSONDecoder().decode(ResourceUploadSession.self, from: JSONEncoder().encode(ready)) == ready)
        for change: (String, Any) in [("state", "cancelled"), ("generation", 0), ("bindableUntilUnixMilliseconds", NSNull())] {
            let mutated = try replacing(JSONEncoder().encode(ready), key: change.0, value: change.1)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(ResourceUploadSession.self, from: mutated) }
        }
        #expect(throws: ResourceValidationError.invalidPart) {
            try ResourceUploadTargetsRequest(locator: locator, generation: 1, partNumbers: [1, 1])
        }
    }

    @Test("presentation leases are viewer/context scoped and cannot exceed five minutes or overflow")
    func presentationLeaseValidation() throws {
        let lease = try makeLease()
        #expect(try JSONDecoder().decode(PresentationAccessLease.self, from: JSONEncoder().encode(lease)) == lease)
        let mutated = try replacing(JSONEncoder().encode(lease), key: "validUntilUnixMilliseconds", value: Int64.max)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(PresentationAccessLease.self, from: mutated) }
        let view = try ProfileView(userID: .init("other"), publicIdentity: nil, avatar: nil, state: .hidden,
            revision: #require(ProfileRevision(rawValue: 1)), visibilityRevision: #require(ProfileRevision(rawValue: 1)))
        #expect(throws: ResourceValidationError.invalidPresentationLease) { try AuthorizedProfilePresentation(view: view, lease: lease) }
    }

    @Test("batch bounds preserve contexts and stale leases do not revive via a newer server clock")
    func batchValidation() throws {
        let lease = try makeLease()
        let otherContext = ProfileViewLookupKey(userID: lease.key.userID, context: .relationship)
        let request = try ProfilePresentationBatchRequest(keys: [lease.key, otherContext])
        #expect(request.keys.count == 2)
        #expect(throws: ResourceValidationError.invalidPresentationLease) { try ProfilePresentationBatchRequest(keys: [lease.key, lease.key]) }
        let view = try ProfileView(userID: lease.key.userID, publicIdentity: nil, avatar: nil, state: .hidden,
            revision: lease.profileRevision, visibilityRevision: lease.visibilityRevision)
        let presentation = try AuthorizedProfilePresentation(view: view, lease: lease)
        #expect(throws: ResourceValidationError.invalidPresentationLease) {
            try ProfilePresentationBatchResponse(serverNowUnixMilliseconds: lease.validUntilUnixMilliseconds,
                results: [.presentation(presentation, avatar: nil)])
        }
        let result = try ProfilePresentationBatchResponse(serverNowUnixMilliseconds: lease.observedAtUnixMilliseconds,
            results: [.presentation(presentation, avatar: nil), .retryable(otherContext)])
        #expect(try JSONDecoder().decode(ProfilePresentationBatchResponse.self, from: JSONEncoder().encode(result)) == result)
    }

    private func makeLease() throws -> PresentationAccessLease {
        try .init(actorUserID: .init("viewer"), deviceID: .init("device"),
            key: .init(userID: .init("author"), context: .room(.init("room"))),
            profileRevision: #require(ProfileRevision(rawValue: 1)), visibilityRevision: #require(ProfileRevision(rawValue: 1)),
            contextRevision: 3, observedAt: expiry, validUntil: expiry.addingTimeInterval(300))
    }

    private func replacing(_ data: Data, key: String, value: Any) throws -> Data {
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object[key] = value
        return try JSONSerialization.data(withJSONObject: object)
    }
}
