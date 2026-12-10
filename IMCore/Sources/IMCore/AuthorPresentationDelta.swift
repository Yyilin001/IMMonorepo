import Foundation

/// Ephemeral, recipient-specific supplement for visible profiles and message authors.
/// It must never enter a message log, message hash, durable projection or journal.
/// `streamID` and `sequence` bind delivery ordering to one negotiated connection;
/// neither is evidence of profile authorization.
public struct AuthorPresentationDelta: Equatable, Codable, Sendable {
    public static let maximumEntries = 16
    /// Bound for the client nonce and its server-relative monotonic timing anchor.
    public static let maximumViewAgeMilliseconds: Int64 = 30_000
    /// Payload budget only. The transport must additionally check the complete
    /// protobuf envelope and frame against its negotiated uncompressed budget.
    public static let maximumEncodedBytes = 32 * 1_024
    /// Includes the frame header and uncompressed protobuf envelope.
    public static let maximumFrameBytes = 33 * 1_024

    public let streamID: UUID
    /// Client-created connection view nonce. Each key is independently authorized.
    public let viewID: UUID
    public let sequence: UInt64
    /// Elapsed monotonic time since the server accepted this view, captured
    /// no later than batch.serverNow. Never a wall-clock offset.
    public let serverViewAgeMilliseconds: Int64
    public let actorUserID: UserID
    public let deviceID: DeviceID
    public let batch: ProfilePresentationBatchResponse
    public let retryAfterMilliseconds: Int64?
    // All public fields are immutable. Retain the representation already
    // encoded for admission instead of encoding every recipient batch again
    // at send time. This implementation detail is not part of wire/equality.
    private var encodedPayload = Data()

    public init(streamID: UUID, viewID: UUID, sequence: UInt64, actorUserID: UserID, deviceID: DeviceID,
                serverViewAgeMilliseconds: Int64, batch: ProfilePresentationBatchResponse,
                retryAfterMilliseconds: Int64? = nil) throws {
        guard sequence > 0, sequence <= UInt64(Int64.max),
              (0..<Self.maximumViewAgeMilliseconds).contains(serverViewAgeMilliseconds),
              actorUserID.uuidValue != nil, deviceID.uuidValue != nil,
              (1...Self.maximumEntries).contains(batch.results.count),
              batch.results.allSatisfy({ $0.key.isValidAuthorPresentationKey })
        else { throw ResourceValidationError.invalidPresentationLease }
        var retryable = false
        for result in batch.results {
            switch result {
            case .presentation(let value, _):
                guard value.lease.actorUserID == actorUserID, value.lease.deviceID == deviceID else {
                    throw ResourceValidationError.invalidPresentationLease
                }
            case .retryable: retryable = true
            case .unavailable: break
            }
        }
        guard retryable == (retryAfterMilliseconds != nil),
              retryAfterMilliseconds.map({ (100...60_000).contains($0) }) ?? true else {
            throw ResourceValidationError.invalidPresentationLease
        }
        self.streamID = streamID; self.viewID = viewID; self.sequence = sequence; self.actorUserID = actorUserID
        self.deviceID = deviceID; self.batch = batch
        self.serverViewAgeMilliseconds = serverViewAgeMilliseconds
        self.retryAfterMilliseconds = retryAfterMilliseconds
        let bytes = try AuthorPresentationDeltaBinaryCodec.encode(self)
        guard bytes.count <= Self.maximumEncodedBytes else {
            throw ResourceValidationError.invalidPresentationLease
        }
        encodedPayload = bytes
    }

    public func encoded() throws -> Data {
        encodedPayload
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.streamID == rhs.streamID && lhs.viewID == rhs.viewID && lhs.sequence == rhs.sequence
            && lhs.serverViewAgeMilliseconds == rhs.serverViewAgeMilliseconds
            && lhs.actorUserID == rhs.actorUserID && lhs.deviceID == rhs.deviceID
            && lhs.batch == rhs.batch && lhs.retryAfterMilliseconds == rhs.retryAfterMilliseconds
    }

    /// Bound the untrusted payload before decoding, including trailing bytes.
    public static func decode(_ bytes: Data) throws -> Self {
        guard !bytes.isEmpty, bytes.count <= maximumEncodedBytes else {
            throw ResourceValidationError.invalidPresentationLease
        }
        return try AuthorPresentationDeltaBinaryCodec.decode(bytes)
    }

    private enum CodingKeys: String, CodingKey {
        case streamID, viewID, sequence, serverViewAgeMilliseconds, actorUserID, deviceID, batch, retryAfterMilliseconds
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(streamID: values.decode(UUID.self, forKey: .streamID),
            viewID: values.decode(UUID.self, forKey: .viewID),
            sequence: values.decode(UInt64.self, forKey: .sequence), actorUserID: values.decode(UserID.self, forKey: .actorUserID),
            deviceID: values.decode(DeviceID.self, forKey: .deviceID),
            serverViewAgeMilliseconds: values.decode(Int64.self, forKey: .serverViewAgeMilliseconds),
            batch: values.decode(ProfilePresentationBatchResponse.self, forKey: .batch),
            retryAfterMilliseconds: values.decodeIfPresent(Int64.self, forKey: .retryAfterMilliseconds))
    }
}

private enum AuthorPresentationDeltaBinaryCodec {
    private static let magic: [UInt8] = [0x49, 0x4D, 0x41, 0x44, 0x01] // "IMAD" + v1

    static func encode(_ delta: AuthorPresentationDelta) throws -> Data {
        var writer = BinaryWriter()
        writer.appendBytes(magic)
        writer.appendUUID(delta.streamID)
        writer.appendUUID(delta.viewID)
        writer.appendUInt64(delta.sequence)
        writer.appendInt64(delta.serverViewAgeMilliseconds)
        try writer.appendIdentifierUUID(delta.actorUserID)
        try writer.appendIdentifierUUID(delta.deviceID)
        writer.appendOptionalInt64(delta.retryAfterMilliseconds)
        writer.appendInt64(delta.batch.serverNowUnixMilliseconds)
        guard let count = UInt8(exactly: delta.batch.results.count) else {
            throw ResourceValidationError.invalidPresentationLease
        }
        writer.appendUInt8(count)
        for entry in delta.batch.results {
            switch entry {
            case .presentation(let authorized, let avatar):
                writer.appendUInt8(1)
                try encodeView(&writer, authorized.view)
                try encodeLease(&writer, authorized.lease)
                if let groupMember = authorized.groupMember {
                    writer.appendUInt8(1)
                    try writer.appendIdentifierUUID(groupMember.roomID)
                    try writer.appendIdentifierUUID(groupMember.userID)
                    try writer.appendOptionalString(groupMember.groupNickname)
                    writer.appendUInt64(groupMember.revision.rawValue)
                } else {
                    writer.appendUInt8(0)
                }
                if let alias = authorized.contactAlias {
                    writer.appendUInt8(1)
                    try writer.appendIdentifierUUID(alias.ownerUserID)
                    try writer.appendIdentifierUUID(alias.targetUserID)
                    try writer.appendOptionalString(alias.remarkName)
                    writer.appendUInt64(alias.revision.rawValue)
                } else {
                    writer.appendUInt8(0)
                }
                if let avatar {
                    writer.appendUInt8(1)
                    try encodeAvatar(&writer, avatar)
                } else {
                    writer.appendUInt8(0)
                }
            case .unavailable(let denial):
                writer.appendUInt8(2)
                try encodeKey(&writer, denial.key)
                try encodeAuthority(&writer, denial.authorityVersion)
            case .retryable(let key):
                writer.appendUInt8(3)
                try encodeKey(&writer, key)
            }
        }
        return writer.data
    }

    static func decode(_ data: Data) throws -> AuthorPresentationDelta {
        var reader = BinaryReader(data: data)
        for expected in magic {
            guard try reader.readUInt8() == expected else {
                throw ResourceValidationError.invalidPresentationLease
            }
        }
        let streamID = try reader.readUUID()
        let viewID = try reader.readUUID()
        let sequence = try reader.readUInt64()
        let serverViewAge = try reader.readInt64()
        let actorUserID = UserID(uuid: try reader.readUUID())
        let deviceID = DeviceID(uuid: try reader.readUUID())
        let retryAfter = try reader.readOptionalInt64()
        let serverNow = try reader.readInt64()
        let count = Int(try reader.readUInt8())
        guard (1...AuthorPresentationDelta.maximumEntries).contains(count) else {
            throw ResourceValidationError.invalidPresentationLease
        }
        var entries: [ProfilePresentationBatchEntry] = []
        entries.reserveCapacity(count)
        for _ in 0..<count {
            switch try reader.readUInt8() {
            case 1:
                let view = try decodeView(&reader)
                let lease = try decodeLease(&reader)
                let groupMember: GroupMemberPresentation?
                switch try reader.readUInt8() {
                case 0: groupMember = nil
                case 1:
                    let roomID = RoomID(uuid: try reader.readUUID())
                    let userID = UserID(uuid: try reader.readUUID())
                    let nickname = try reader.readOptionalString()
                    let revision = try requireRevision(try reader.readUInt64())
                    groupMember = try GroupMemberPresentation(roomID: roomID, userID: userID, groupNickname: nickname, revision: revision)
                default: throw ResourceValidationError.invalidPresentationLease
                }
                let contactAlias: ContactAlias?
                switch try reader.readUInt8() {
                case 0: contactAlias = nil
                case 1:
                    let ownerID = UserID(uuid: try reader.readUUID())
                    let targetID = UserID(uuid: try reader.readUUID())
                    let remark = try reader.readOptionalString()
                    let revision = try requireRevision(try reader.readUInt64())
                    contactAlias = try ContactAlias(ownerUserID: ownerID, targetUserID: targetID, remarkName: remark, revision: revision)
                default: throw ResourceValidationError.invalidPresentationLease
                }
                let avatar: ResourceAvatarAccess?
                switch try reader.readUInt8() {
                case 0: avatar = nil
                case 1: avatar = try decodeAvatar(&reader)
                default: throw ResourceValidationError.invalidPresentationLease
                }
                let authorized = try AuthorizedProfilePresentation(view: view, lease: lease, groupMember: groupMember, contactAlias: contactAlias)
                entries.append(.presentation(authorized, avatar: avatar))
            case 2:
                let key = try decodeKey(&reader)
                let authority = try decodeAuthority(&reader)
                entries.append(.unavailable(try PresentationDenial(key: key, authorityVersion: authority)))
            case 3:
                entries.append(.retryable(try decodeKey(&reader)))
            default:
                throw ResourceValidationError.invalidPresentationLease
            }
        }
        guard reader.isAtEnd else { throw ResourceValidationError.invalidPresentationLease }
        let batch = try ProfilePresentationBatchResponse(serverNowUnixMilliseconds: serverNow, results: entries)
        return try AuthorPresentationDelta(
            streamID: streamID,
            viewID: viewID,
            sequence: sequence,
            actorUserID: actorUserID,
            deviceID: deviceID,
            serverViewAgeMilliseconds: serverViewAge,
            batch: batch,
            retryAfterMilliseconds: retryAfter
        )
    }

    private static func encodeKey(_ writer: inout BinaryWriter, _ key: ProfileViewLookupKey) throws {
        try writer.appendIdentifierUUID(key.userID)
        switch key.context {
        case .relationship:
            writer.appendUInt8(1)
        case .directConversation:
            writer.appendUInt8(2)
        case .room(let roomID):
            writer.appendUInt8(3)
            try writer.appendIdentifierUUID(roomID)
        case .groupJoinReview(let roomID):
            writer.appendUInt8(4)
            try writer.appendIdentifierUUID(roomID)
        }
    }

    private static func decodeKey(_ reader: inout BinaryReader) throws -> ProfileViewLookupKey {
        let userID = UserID(uuid: try reader.readUUID())
        let context: ProfileViewContext
        switch try reader.readUInt8() {
        case 1: context = .relationship
        case 2: context = .directConversation
        case 3: context = .room(RoomID(uuid: try reader.readUUID()))
        case 4: context = .groupJoinReview(RoomID(uuid: try reader.readUUID()))
        default: throw ResourceValidationError.invalidPresentationLease
        }
        return ProfileViewLookupKey(userID: userID, context: context)
    }

    private static func encodeAuthority(_ writer: inout BinaryWriter, _ value: PresentationAuthorityVersion) throws {
        writer.appendUInt64(value.controlSequence)
        if let roomID = value.roomID {
            writer.appendUInt8(1)
            try writer.appendIdentifierUUID(roomID)
        } else {
            writer.appendUInt8(0)
        }
        writer.appendUInt64(value.membershipRevision)
        writer.appendUInt64(value.permissionRevision)
    }

    private static func decodeAuthority(_ reader: inout BinaryReader) throws -> PresentationAuthorityVersion {
        let controlSequence = try reader.readUInt64()
        let roomID: RoomID?
        switch try reader.readUInt8() {
        case 0: roomID = nil
        case 1: roomID = RoomID(uuid: try reader.readUUID())
        default: throw ResourceValidationError.invalidPresentationLease
        }
        let membershipRevision = try reader.readUInt64()
        let permissionRevision = try reader.readUInt64()
        return try PresentationAuthorityVersion(
            controlSequence: controlSequence,
            roomID: roomID,
            membershipRevision: membershipRevision,
            permissionRevision: permissionRevision
        )
    }

    private static func encodeView(_ writer: inout BinaryWriter, _ view: ProfileView) throws {
        try writer.appendIdentifierUUID(view.userID)
        let stateTag: UInt8 = switch view.state {
        case .active: 1
        case .deleted: 2
        case .suspended: 3
        case .hidden: 4
        }
        writer.appendUInt8(stateTag)
        writer.appendUInt64(view.revision.rawValue)
        writer.appendUInt64(view.visibilityRevision.rawValue)
        if let identity = view.publicIdentity {
            writer.appendUInt8(1)
            try writer.appendIdentifierUUID(identity.userID)
            try writer.appendString(identity.handle.rawValue)
            try writer.appendString(identity.displayName)
            let kindTag: UInt8 = switch identity.accountKind {
            case .regular: 1
            case .system: 2
            case .customerSupport: 3
            }
            writer.appendUInt8(kindTag)
        } else {
            writer.appendUInt8(0)
        }
        if let avatar = view.avatar {
            writer.appendUInt8(1)
            try writer.appendIdentifierUUID(avatar.mediaID)
        } else {
            writer.appendUInt8(0)
        }
    }

    private static func decodeView(_ reader: inout BinaryReader) throws -> ProfileView {
        let userID = UserID(uuid: try reader.readUUID())
        let state: ProfileState = switch try reader.readUInt8() {
        case 1: .active
        case 2: .deleted
        case 3: .suspended
        case 4: .hidden
        default: throw ResourceValidationError.invalidPresentationLease
        }
        let revision = try requireRevision(try reader.readUInt64())
        let visibilityRevision = try requireRevision(try reader.readUInt64())
        let publicIdentity: PublicIdentity?
        switch try reader.readUInt8() {
        case 0: publicIdentity = nil
        case 1:
            let idUser = UserID(uuid: try reader.readUUID())
            let handle = try PublicHandle(try reader.readString())
            let displayName = try reader.readString()
            let accountKind: AccountKind = switch try reader.readUInt8() {
            case 1: .regular
            case 2: .system
            case 3: .customerSupport
            default: throw ResourceValidationError.invalidPresentationLease
            }
            publicIdentity = try PublicIdentity(userID: idUser, handle: handle, displayName: displayName, accountKind: accountKind)
        default: throw ResourceValidationError.invalidPresentationLease
        }
        let avatar: AvatarReference?
        switch try reader.readUInt8() {
        case 0: avatar = nil
        case 1: avatar = AvatarReference(mediaID: MediaID(uuid: try reader.readUUID()))
        default: throw ResourceValidationError.invalidPresentationLease
        }
        return try ProfileView(
            userID: userID,
            publicIdentity: publicIdentity,
            avatar: avatar,
            state: state,
            revision: revision,
            visibilityRevision: visibilityRevision
        )
    }

    private static func encodeLease(_ writer: inout BinaryWriter, _ lease: PresentationAccessLease) throws {
        try writer.appendIdentifierUUID(lease.actorUserID)
        try writer.appendIdentifierUUID(lease.deviceID)
        try encodeKey(&writer, lease.key)
        writer.appendUInt64(lease.profileRevision.rawValue)
        writer.appendUInt64(lease.visibilityRevision.rawValue)
        writer.appendUInt64(lease.contextRevision)
        try encodeAuthority(&writer, lease.authorityVersion)
        writer.appendInt64(lease.observedAtUnixMilliseconds)
        writer.appendInt64(lease.validUntilUnixMilliseconds)
    }

    private static func decodeLease(_ reader: inout BinaryReader) throws -> PresentationAccessLease {
        let actorUserID = UserID(uuid: try reader.readUUID())
        let deviceID = DeviceID(uuid: try reader.readUUID())
        let key = try decodeKey(&reader)
        let profileRevision = try requireRevision(try reader.readUInt64())
        let visibilityRevision = try requireRevision(try reader.readUInt64())
        let contextRevision = try reader.readUInt64()
        let authority = try decodeAuthority(&reader)
        let observedMs = try reader.readInt64()
        let validUntilMs = try reader.readInt64()
        return try PresentationAccessLease(
            actorUserID: actorUserID,
            deviceID: deviceID,
            key: key,
            profileRevision: profileRevision,
            visibilityRevision: visibilityRevision,
            contextRevision: contextRevision,
            authorityVersion: authority,
            observedAt: ResourceTime.date(observedMs),
            validUntil: ResourceTime.date(validUntilMs)
        )
    }

    private static func encodeAvatar(_ writer: inout BinaryWriter, _ avatar: ResourceAvatarAccess) throws {
        try writer.appendIdentifierUUID(avatar.mediaID)
        try writer.appendString(avatar.variantID.rawValue)
        writer.appendInt64(avatar.version)
        writer.appendData(try avatar.checksum.sha256WireBytes())
        writer.appendInt64(avatar.byteCount)
        if let plan = avatar.plan {
            writer.appendUInt8(1)
            writer.appendUInt32(UInt32(plan.version))
            try writer.appendString(plan.url.absoluteString)
            guard let headerCount = UInt8(exactly: plan.headers.count) else {
                throw ResourceValidationError.invalidPresentationLease
            }
            writer.appendUInt8(headerCount)
            for header in plan.headers {
                try writer.appendString(header.name)
                try writer.appendString(header.value)
                writer.appendUInt8(header.kind == .content ? 1 : 2)
            }
            writer.appendInt64(plan.expiresAtUnixMilliseconds)
            writer.appendInt64(plan.expectedByteCount)
            if let checksum = plan.checksum {
                writer.appendUInt8(1)
                writer.appendData(try checksum.sha256WireBytes())
            } else {
                writer.appendUInt8(0)
            }
            if let grant = plan.backgroundDownloadAuthorization {
                writer.appendUInt8(1)
                writer.appendUUID(grant.id)
                writer.appendInt64(grant.expectedByteCount)
                writer.appendData(try grant.checksum.sha256WireBytes())
                writer.appendInt64(grant.issuedAtMilliseconds)
                writer.appendInt64(grant.expiresAtMilliseconds)
            } else {
                writer.appendUInt8(0)
            }
        } else {
            writer.appendUInt8(0)
        }
    }

    private static func decodeAvatar(_ reader: inout BinaryReader) throws -> ResourceAvatarAccess {
        let mediaID = MediaID(uuid: try reader.readUUID())
        let variantID = try ResourceVariantID(try reader.readString())
        let version = try reader.readInt64()
        let checksum = try ResourceChecksum(sha256WireBytes: try reader.readData(count: 32))
        let byteCount = try reader.readInt64()
        let plan: ResourceTransferPlan?
        switch try reader.readUInt8() {
        case 0:
            plan = nil
        case 1:
            let planVersion = Int(try reader.readUInt32())
            let urlText = try reader.readString()
            guard let url = URL(string: urlText) else {
                throw ResourceValidationError.invalidPresentationLease
            }
            let headerCount = Int(try reader.readUInt8())
            var headers: [ResourceTransferHeader] = []
            headers.reserveCapacity(headerCount)
            for _ in 0..<headerCount {
                let name = try reader.readString()
                let value = try reader.readString()
                let kind: ResourceTransferHeader.Kind = switch try reader.readUInt8() {
                case 1: .content
                case 2: .objectCapability
                default: throw ResourceValidationError.invalidPresentationLease
                }
                headers.append(try ResourceTransferHeader(name: name, value: value, kind: kind))
            }
            let expiresMs = try reader.readInt64()
            let expectedBytes = try reader.readInt64()
            let planChecksum: ResourceChecksum?
            switch try reader.readUInt8() {
            case 0: planChecksum = nil
            case 1: planChecksum = try ResourceChecksum(sha256WireBytes: try reader.readData(count: 32))
            default: throw ResourceValidationError.invalidPresentationLease
            }
            let bgGrant: ResourceBackgroundDownloadAuthorization?
            switch try reader.readUInt8() {
            case 0: bgGrant = nil
            case 1:
                let grantID = try reader.readUUID()
                let grantBytes = try reader.readInt64()
                let grantChecksum = try ResourceChecksum(sha256WireBytes: try reader.readData(count: 32))
                let issuedMs = try reader.readInt64()
                let grantExpiresMs = try reader.readInt64()
                bgGrant = try ResourceBackgroundDownloadAuthorization(
                    id: grantID,
                    expectedByteCount: grantBytes,
                    checksum: grantChecksum,
                    issuedAt: ResourceTime.date(issuedMs),
                    expiresAt: ResourceTime.date(grantExpiresMs)
                )
            default: throw ResourceValidationError.invalidPresentationLease
            }
            plan = try ResourceTransferPlan(
                version: planVersion,
                mode: .httpGet,
                url: url,
                headers: headers,
                expiresAt: ResourceTime.date(expiresMs),
                expectedByteCount: expectedBytes,
                checksum: planChecksum,
                backgroundDownloadAuthorization: bgGrant
            )
        default:
            throw ResourceValidationError.invalidPresentationLease
        }
        return try ResourceAvatarAccess(
            mediaID: mediaID,
            variantID: variantID,
            version: version,
            checksum: checksum,
            byteCount: byteCount,
            plan: plan
        )
    }

    private static func requireRevision(_ raw: UInt64) throws -> ProfileRevision {
        guard let revision = ProfileRevision(rawValue: raw) else {
            throw ResourceValidationError.invalidPresentationLease
        }
        return revision
    }

    private struct BinaryWriter {
        var data = Data()
        mutating func appendUInt8(_ value: UInt8) { data.append(value) }
        mutating func appendBytes(_ bytes: [UInt8]) { data.append(contentsOf: bytes) }
        mutating func appendData(_ value: Data) { data.append(value) }
        mutating func appendUUID(_ uuid: UUID) { data.append(uuid.wireBytes) }
        mutating func appendIdentifierUUID<T>(_ id: Identifier<T>) throws {
            guard let bytes = id.wireBytes else { throw ResourceValidationError.invalidPresentationLease }
            data.append(bytes)
        }
        mutating func appendUInt16(_ value: UInt16) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
        }
        mutating func appendUInt32(_ value: UInt32) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
        }
        mutating func appendUInt64(_ value: UInt64) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
        }
        mutating func appendInt64(_ value: Int64) {
            appendUInt64(UInt64(bitPattern: value))
        }
        mutating func appendOptionalInt64(_ value: Int64?) {
            if let value {
                appendUInt8(1)
                appendInt64(value)
            } else {
                appendUInt8(0)
            }
        }
        mutating func appendString(_ value: String) throws {
            let utf8 = Data(value.utf8)
            guard let length = UInt16(exactly: utf8.count) else {
                throw ResourceValidationError.invalidPresentationLease
            }
            appendUInt16(length)
            data.append(utf8)
        }
        mutating func appendOptionalString(_ value: String?) throws {
            if let value {
                appendUInt8(1)
                try appendString(value)
            } else {
                appendUInt8(0)
            }
        }
    }

    private struct BinaryReader {
        let data: Data
        var cursor: Data.Index
        init(data: Data) { self.data = data; self.cursor = data.startIndex }
        var isAtEnd: Bool { cursor == data.endIndex }

        mutating func readUInt8() throws -> UInt8 {
            guard data.endIndex - cursor >= 1 else { throw ResourceValidationError.invalidPresentationLease }
            let value = data[cursor]
            cursor += 1
            return value
        }
        mutating func readData(count: Int) throws -> Data {
            guard count >= 0, data.endIndex - cursor >= count else {
                throw ResourceValidationError.invalidPresentationLease
            }
            let slice = Data(data[cursor..<(cursor + count)])
            cursor += count
            return slice
        }
        mutating func readUUID() throws -> UUID {
            try UUID(wireBytes: try readData(count: 16))
        }
        mutating func readUInt16() throws -> UInt16 {
            guard data.endIndex - cursor >= 2 else { throw ResourceValidationError.invalidPresentationLease }
            let value = (UInt16(data[cursor]) << 8) | UInt16(data[cursor + 1])
            cursor += 2
            return value
        }
        mutating func readUInt32() throws -> UInt32 {
            guard data.endIndex - cursor >= 4 else { throw ResourceValidationError.invalidPresentationLease }
            var result: UInt32 = 0
            for i in 0..<4 { result = (result << 8) | UInt32(data[cursor + i]) }
            cursor += 4
            return result
        }
        mutating func readUInt64() throws -> UInt64 {
            guard data.endIndex - cursor >= 8 else { throw ResourceValidationError.invalidPresentationLease }
            var result: UInt64 = 0
            for i in 0..<8 { result = (result << 8) | UInt64(data[cursor + i]) }
            cursor += 8
            return result
        }
        mutating func readInt64() throws -> Int64 {
            Int64(bitPattern: try readUInt64())
        }
        mutating func readOptionalInt64() throws -> Int64? {
            switch try readUInt8() {
            case 0: nil
            case 1: try readInt64()
            default: throw ResourceValidationError.invalidPresentationLease
            }
        }
        mutating func readString() throws -> String {
            let length = Int(try readUInt16())
            let bytes = try readData(count: length)
            guard let string = String(data: bytes, encoding: .utf8) else {
                throw ResourceValidationError.invalidPresentationLease
            }
            return string
        }
        mutating func readOptionalString() throws -> String? {
            switch try readUInt8() {
            case 0: nil
            case 1: try readString()
            default: throw ResourceValidationError.invalidPresentationLease
            }
        }
    }
}
