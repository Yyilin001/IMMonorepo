import Foundation
import IMCore

/// Shared Protobuf codecs for the live Author Presentation control messages and delta stream.
public enum AuthorPresentationWireCodec {
    public static func encode(key: ProfileViewLookupKey) throws -> IMProfilePresentationKey {
        var wire = IMProfilePresentationKey()
        guard let userBytes = key.userID.wireBytes else {
            throw ResourceValidationError.invalidPresentationLease
        }
        wire.userID = userBytes
        switch key.context {
        case .relationship:
            wire.relationship = true
        case .directConversation:
            wire.directConversation = true
        case .room(let roomID):
            guard let roomBytes = roomID.wireBytes else {
                throw ResourceValidationError.invalidPresentationLease
            }
            wire.roomID = roomBytes
        case .groupJoinReview(let roomID):
            guard let roomBytes = roomID.wireBytes else {
                throw ResourceValidationError.invalidPresentationLease
            }
            wire.groupJoinReviewRoomID = roomBytes
        }
        return wire
    }

    public static func decode(key wire: IMProfilePresentationKey) throws -> ProfileViewLookupKey {
        let userID: UserID
        do {
            userID = try UserID(wireBytes: wire.userID)
        } catch {
            throw ResourceValidationError.invalidPresentationLease
        }
        let context: ProfileViewContext
        switch wire.context {
        case .relationship(true)?:
            context = .relationship
        case .directConversation(true)?:
            context = .directConversation
        case .roomID(let bytes)?:
            do {
                context = .room(try RoomID(wireBytes: bytes))
            } catch {
                throw ResourceValidationError.invalidPresentationLease
            }
        case .groupJoinReviewRoomID(let bytes)?:
            do {
                context = .groupJoinReview(try RoomID(wireBytes: bytes))
            } catch {
                throw ResourceValidationError.invalidPresentationLease
            }
        default:
            throw ResourceValidationError.invalidPresentationLease
        }
        return ProfileViewLookupKey(userID: userID, context: context)
    }

    public static func encode(start value: AuthorPresentationStart) throws -> IMAuthorPresentationStart {
        var wire = IMAuthorPresentationStart()
        wire.streamID = value.streamID.wireBytes
        wire.viewID = value.viewID.wireBytes
        wire.messageRoomIds = try value.messageRoomIDs.map { room in
            guard let bytes = room.wireBytes else { throw ResourceValidationError.invalidPresentationLease }
            return bytes
        }
        return wire
    }

    public static func decode(start wire: IMAuthorPresentationStart) throws -> AuthorPresentationStart {
        do {
            return try AuthorPresentationStart(
                streamID: UUID(wireBytes: wire.streamID),
                viewID: UUID(wireBytes: wire.viewID),
                messageRoomIDs: wire.messageRoomIds.map { try RoomID(wireBytes: $0) }
            )
        } catch {
            throw ResourceValidationError.invalidPresentationLease
        }
    }

    public static func encode(interests value: AuthorPresentationInterests) throws -> IMAuthorPresentationInterests {
        var wire = IMAuthorPresentationInterests()
        wire.streamID = value.streamID.wireBytes
        wire.viewID = value.viewID.wireBytes
        wire.sequence = value.sequence
        wire.keys = try value.keys.map(encode(key:))
        return wire
    }

    public static func decode(interests wire: IMAuthorPresentationInterests) throws -> AuthorPresentationInterests {
        do {
            return try AuthorPresentationInterests(
                streamID: UUID(wireBytes: wire.streamID),
                viewID: UUID(wireBytes: wire.viewID),
                sequence: wire.sequence,
                keys: wire.keys.map(decode(key:))
            )
        } catch {
            throw ResourceValidationError.invalidPresentationLease
        }
    }

    public static func encode(receipt value: AuthorPresentationReceipt) throws -> IMAuthorPresentationReceipt {
        guard let remaining = UInt32(exactly: value.minimumRemainingMilliseconds) else {
            throw ResourceValidationError.invalidPresentationLease
        }
        var wire = IMAuthorPresentationReceipt()
        wire.streamID = value.streamID.wireBytes
        wire.viewID = value.viewID.wireBytes
        wire.sequence = value.sequence
        wire.keys = try value.keys.map(encode(key:))
        wire.minimumRemainingMilliseconds = remaining
        return wire
    }

    public static func decode(receipt wire: IMAuthorPresentationReceipt) throws -> AuthorPresentationReceipt {
        guard wire.hasMinimumRemainingMilliseconds else {
            throw ResourceValidationError.invalidPresentationLease
        }
        do {
            return try AuthorPresentationReceipt(
                streamID: UUID(wireBytes: wire.streamID),
                viewID: UUID(wireBytes: wire.viewID),
                sequence: wire.sequence,
                keys: wire.keys.map(decode(key:)),
                minimumRemainingMilliseconds: Int64(wire.minimumRemainingMilliseconds)
            )
        } catch {
            throw ResourceValidationError.invalidPresentationLease
        }
    }

    public static func encode(delta value: AuthorPresentationDelta) throws -> IMAuthorPresentationDelta {
        var wire = IMAuthorPresentationDelta()
        wire.streamID = value.streamID.wireBytes
        wire.viewID = value.viewID.wireBytes
        wire.sequence = value.sequence
        wire.serverViewAgeMs = value.serverViewAgeMilliseconds
        guard let actorBytes = value.actorUserID.wireBytes,
              let deviceBytes = value.deviceID.wireBytes
        else {
            throw ResourceValidationError.invalidPresentationLease
        }
        wire.actorUserID = actorBytes
        wire.deviceID = deviceBytes
        wire.serverNowMs = value.batch.serverNowUnixMilliseconds
        wire.results = try value.batch.results.map(encode(batchEntry:))
        if let retryAfter = value.retryAfterMilliseconds {
            wire.retryAfterMs = retryAfter
        }
        return wire
    }

    public static func decode(delta wire: IMAuthorPresentationDelta) throws -> AuthorPresentationDelta {
        let streamID: UUID
        let viewID: UUID
        let actorUserID: UserID
        let deviceID: DeviceID
        do {
            streamID = try UUID(wireBytes: wire.streamID)
            viewID = try UUID(wireBytes: wire.viewID)
            actorUserID = try UserID(wireBytes: wire.actorUserID)
            deviceID = try DeviceID(wireBytes: wire.deviceID)
        } catch {
            throw ResourceValidationError.invalidPresentationLease
        }
        let entries = try wire.results.map(decode(batchEntry:))
        let batch = try ProfilePresentationBatchResponse(
            serverNowUnixMilliseconds: wire.serverNowMs,
            results: entries
        )
        return try AuthorPresentationDelta(
            streamID: streamID,
            viewID: viewID,
            sequence: wire.sequence,
            actorUserID: actorUserID,
            deviceID: deviceID,
            serverViewAgeMilliseconds: wire.serverViewAgeMs,
            batch: batch,
            retryAfterMilliseconds: wire.hasRetryAfterMs ? wire.retryAfterMs : nil
        )
    }

    private static func encode(batchEntry entry: ProfilePresentationBatchEntry) throws -> IMProfilePresentationBatchEntryWire {
        var wire = IMProfilePresentationBatchEntryWire()
        switch entry {
        case .presentation(let authorized, let avatar):
            var item = IMAuthorizedProfilePresentationEntryWire()
            item.view = try encode(view: authorized.view)
            item.lease = try encode(lease: authorized.lease)
            if let groupMember = authorized.groupMember {
                var memberWire = IMGroupMemberPresentationWire()
                guard let rBytes = groupMember.roomID.wireBytes, let uBytes = groupMember.userID.wireBytes else {
                    throw ResourceValidationError.invalidPresentationLease
                }
                memberWire.roomID = rBytes
                memberWire.userID = uBytes
                if let nickname = groupMember.groupNickname { memberWire.groupNickname = nickname }
                memberWire.revision = groupMember.revision.rawValue
                item.groupMember = memberWire
            }
            if let alias = authorized.contactAlias {
                var aliasWire = IMContactAliasPresentationWire()
                guard let oBytes = alias.ownerUserID.wireBytes, let tBytes = alias.targetUserID.wireBytes else {
                    throw ResourceValidationError.invalidPresentationLease
                }
                aliasWire.ownerUserID = oBytes
                aliasWire.targetUserID = tBytes
                if let remark = alias.remarkName { aliasWire.remarkName = remark }
                aliasWire.revision = alias.revision.rawValue
                item.contactAlias = aliasWire
            }
            if let avatar {
                item.avatar = try encode(avatar: avatar)
            }
            wire.presentation = item
        case .unavailable(let denial):
            var item = IMPresentationDenialWire()
            item.key = try encode(key: denial.key)
            item.authorityVersion = try encode(authority: denial.authorityVersion)
            wire.unavailable = item
        case .retryable(let key):
            wire.retryable = try encode(key: key)
        }
        return wire
    }

    private static func decode(batchEntry wire: IMProfilePresentationBatchEntryWire) throws -> ProfilePresentationBatchEntry {
        switch wire.entry {
        case .presentation(let item)?:
            guard item.hasView, item.hasLease else {
                throw ResourceValidationError.invalidPresentationLease
            }
            let view = try decode(view: item.view)
            let lease = try decode(lease: item.lease)
            let groupMember: GroupMemberPresentation?
            if item.hasGroupMember {
                let gm = item.groupMember
                let roomID = try requireUUID(RoomID.self, gm.roomID)
                let userID = try requireUUID(UserID.self, gm.userID)
                let rev = try requireRevision(gm.revision)
                groupMember = try GroupMemberPresentation(
                    roomID: roomID,
                    userID: userID,
                    groupNickname: gm.hasGroupNickname ? gm.groupNickname : nil,
                    revision: rev
                )
            } else {
                groupMember = nil
            }
            let contactAlias: ContactAlias?
            if item.hasContactAlias {
                let ca = item.contactAlias
                let ownerID = try requireUUID(UserID.self, ca.ownerUserID)
                let targetID = try requireUUID(UserID.self, ca.targetUserID)
                let rev = try requireRevision(ca.revision)
                contactAlias = try ContactAlias(
                    ownerUserID: ownerID,
                    targetUserID: targetID,
                    remarkName: ca.hasRemarkName ? ca.remarkName : nil,
                    revision: rev
                )
            } else {
                contactAlias = nil
            }
            let avatar = item.hasAvatar ? try decode(avatar: item.avatar) : nil
            let authorized = try AuthorizedProfilePresentation(
                view: view,
                lease: lease,
                groupMember: groupMember,
                contactAlias: contactAlias
            )
            return .presentation(authorized, avatar: avatar)
        case .unavailable(let item)?:
            guard item.hasKey, item.hasAuthorityVersion else {
                throw ResourceValidationError.invalidPresentationLease
            }
            return .unavailable(try PresentationDenial(
                key: decode(key: item.key),
                authorityVersion: decode(authority: item.authorityVersion)
            ))
        case .retryable(let keyWire)?:
            return .retryable(try decode(key: keyWire))
        case nil:
            throw ResourceValidationError.invalidPresentationLease
        }
    }

    private static func encode(authority value: PresentationAuthorityVersion) throws -> IMPresentationAuthorityVersionWire {
        var wire = IMPresentationAuthorityVersionWire()
        wire.controlSequence = value.controlSequence
        if let roomID = value.roomID {
            guard let bytes = roomID.wireBytes else { throw ResourceValidationError.invalidPresentationLease }
            wire.roomID = bytes
        }
        wire.membershipRevision = value.membershipRevision
        wire.permissionRevision = value.permissionRevision
        return wire
    }

    private static func decode(authority wire: IMPresentationAuthorityVersionWire) throws -> PresentationAuthorityVersion {
        let roomID = wire.hasRoomID ? try requireUUID(RoomID.self, wire.roomID) : nil
        return try PresentationAuthorityVersion(
            controlSequence: wire.controlSequence,
            roomID: roomID,
            membershipRevision: wire.membershipRevision,
            permissionRevision: wire.permissionRevision
        )
    }

    private static func encode(view value: ProfileView) throws -> IMProfileViewWire {
        var wire = IMProfileViewWire()
        guard let userBytes = value.userID.wireBytes else { throw ResourceValidationError.invalidPresentationLease }
        wire.userID = userBytes
        if let identity = value.publicIdentity {
            var idWire = IMPublicIdentityWire()
            guard let idBytes = identity.userID.wireBytes else { throw ResourceValidationError.invalidPresentationLease }
            idWire.userID = idBytes
            idWire.handle = identity.handle.rawValue
            idWire.displayName = identity.displayName
            idWire.accountKind = RealtimeWirePrimitivesCodec.encode(accountKind: identity.accountKind)
            wire.publicIdentity = idWire
        }
        if let avatar = value.avatar {
            guard let mediaBytes = avatar.mediaID.wireBytes else { throw ResourceValidationError.invalidPresentationLease }
            wire.avatarMediaID = mediaBytes
        }
        wire.state = RealtimeWirePrimitivesCodec.encode(profileState: value.state)
        wire.revision = value.revision.rawValue
        wire.visibilityRevision = value.visibilityRevision.rawValue
        return wire
    }

    private static func decode(view wire: IMProfileViewWire) throws -> ProfileView {
        let userID = try requireUUID(UserID.self, wire.userID)
        guard let state = RealtimeWirePrimitivesCodec.decode(profileState: wire.state) else {
            throw ResourceValidationError.invalidPresentationLease
        }
        let revision = try requireRevision(wire.revision)
        let visibilityRevision = try requireRevision(wire.visibilityRevision)
        let publicIdentity: PublicIdentity?
        if wire.hasPublicIdentity {
            let idWire = wire.publicIdentity
            let idUser = try requireUUID(UserID.self, idWire.userID)
            guard let accountKind = RealtimeWirePrimitivesCodec.decode(accountKind: idWire.accountKind) else {
                throw ResourceValidationError.invalidPresentationLease
            }
            do {
                let handle = try PublicHandle(idWire.handle)
                publicIdentity = try PublicIdentity(
                    userID: idUser,
                    handle: handle,
                    displayName: idWire.displayName,
                    accountKind: accountKind
                )
            } catch {
                throw ResourceValidationError.invalidPresentationLease
            }
        } else {
            publicIdentity = nil
        }
        let avatar: AvatarReference? = wire.hasAvatarMediaID
            ? AvatarReference(mediaID: try requireUUID(MediaID.self, wire.avatarMediaID))
            : nil
        do {
            return try ProfileView(
                userID: userID,
                publicIdentity: publicIdentity,
                avatar: avatar,
                state: state,
                revision: revision,
                visibilityRevision: visibilityRevision
            )
        } catch {
            throw ResourceValidationError.invalidPresentationLease
        }
    }

    private static func encode(lease value: PresentationAccessLease) throws -> IMPresentationAccessLeaseWire {
        var wire = IMPresentationAccessLeaseWire()
        guard let actorBytes = value.actorUserID.wireBytes,
              let deviceBytes = value.deviceID.wireBytes
        else {
            throw ResourceValidationError.invalidPresentationLease
        }
        wire.actorUserID = actorBytes
        wire.deviceID = deviceBytes
        wire.key = try encode(key: value.key)
        wire.profileRevision = value.profileRevision.rawValue
        wire.visibilityRevision = value.visibilityRevision.rawValue
        wire.contextRevision = value.contextRevision
        wire.authorityVersion = try encode(authority: value.authorityVersion)
        wire.observedAtMs = value.observedAtUnixMilliseconds
        wire.validUntilMs = value.validUntilUnixMilliseconds
        return wire
    }

    private static func decode(lease wire: IMPresentationAccessLeaseWire) throws -> PresentationAccessLease {
        guard wire.hasKey, wire.hasAuthorityVersion else {
            throw ResourceValidationError.invalidPresentationLease
        }
        return try PresentationAccessLease(
            actorUserID: requireUUID(UserID.self, wire.actorUserID),
            deviceID: requireUUID(DeviceID.self, wire.deviceID),
            key: decode(key: wire.key),
            profileRevision: requireRevision(wire.profileRevision),
            visibilityRevision: requireRevision(wire.visibilityRevision),
            contextRevision: wire.contextRevision,
            authorityVersion: decode(authority: wire.authorityVersion),
            observedAt: Date(timeIntervalSince1970: Double(wire.observedAtMs) / 1_000),
            validUntil: Date(timeIntervalSince1970: Double(wire.validUntilMs) / 1_000)
        )
    }

    private static func encode(avatar value: ResourceAvatarAccess) throws -> IMResourceAvatarAccessWire {
        var wire = IMResourceAvatarAccessWire()
        guard let mediaBytes = value.mediaID.wireBytes else {
            throw ResourceValidationError.invalidPresentationLease
        }
        wire.mediaID = mediaBytes
        wire.variantID = value.variantID.rawValue
        wire.version = value.version
        wire.sha256Checksum = try value.checksum.sha256WireBytes()
        wire.byteCount = value.byteCount
        if let plan = value.plan {
            var planWire = IMResourceTransferPlanWire()
            planWire.version = UInt32(plan.version)
            planWire.mode = .httpGet
            planWire.url = plan.url.absoluteString
            planWire.headers = plan.headers.map { header in
                var h = IMResourceTransferHeaderWire()
                h.name = header.name
                h.value = header.value
                h.kind = header.kind == .content ? .content : .objectCapability
                return h
            }
            planWire.expiresAtMs = plan.expiresAtUnixMilliseconds
            planWire.expectedByteCount = plan.expectedByteCount
            if let checksum = plan.checksum {
                planWire.sha256Checksum = try checksum.sha256WireBytes()
            }
            if let grant = plan.backgroundDownloadAuthorization {
                var g = IMResourceBackgroundDownloadAuthorizationWire()
                g.id = grant.id.wireBytes
                g.expectedByteCount = grant.expectedByteCount
                g.sha256Checksum = try grant.checksum.sha256WireBytes()
                g.issuedAtMs = grant.issuedAtMilliseconds
                g.expiresAtMs = grant.expiresAtMilliseconds
                planWire.backgroundDownloadAuthorization = g
            }
            wire.plan = planWire
        }
        return wire
    }

    private static func decode(avatar wire: IMResourceAvatarAccessWire) throws -> ResourceAvatarAccess {
        let mediaID = try requireUUID(MediaID.self, wire.mediaID)
        let variantID: ResourceVariantID
        do {
            variantID = try ResourceVariantID(wire.variantID)
        } catch {
            throw ResourceValidationError.invalidPresentationLease
        }
        let checksum = try ResourceChecksum(sha256WireBytes: wire.sha256Checksum)
        let plan: ResourceTransferPlan?
        if wire.hasPlan {
            let p = wire.plan
            guard p.mode == .httpGet, let url = URL(string: p.url) else {
                throw ResourceValidationError.invalidPresentationLease
            }
            let headers = try p.headers.map { h -> ResourceTransferHeader in
                let kind: ResourceTransferHeader.Kind
                switch h.kind {
                case .content: kind = .content
                case .objectCapability: kind = .objectCapability
                case .unspecified, .UNRECOGNIZED: throw ResourceValidationError.invalidPresentationLease
                }
                return try ResourceTransferHeader(name: h.name, value: h.value, kind: kind)
            }
            let planChecksum = p.hasSha256Checksum ? try ResourceChecksum(sha256WireBytes: p.sha256Checksum) : nil
            let bgGrant: ResourceBackgroundDownloadAuthorization?
            if p.hasBackgroundDownloadAuthorization {
                let g = p.backgroundDownloadAuthorization
                let grantID: UUID
                do { grantID = try UUID(wireBytes: g.id) }
                catch { throw ResourceValidationError.invalidPresentationLease }
                bgGrant = try ResourceBackgroundDownloadAuthorization(
                    id: grantID,
                    expectedByteCount: g.expectedByteCount,
                    checksum: try ResourceChecksum(sha256WireBytes: g.sha256Checksum),
                    issuedAt: Date(timeIntervalSince1970: Double(g.issuedAtMs) / 1_000),
                    expiresAt: Date(timeIntervalSince1970: Double(g.expiresAtMs) / 1_000)
                )
            } else {
                bgGrant = nil
            }
            plan = try ResourceTransferPlan(
                version: Int(p.version),
                mode: .httpGet,
                url: url,
                headers: headers,
                expiresAt: Date(timeIntervalSince1970: Double(p.expiresAtMs) / 1_000),
                expectedByteCount: p.expectedByteCount,
                checksum: planChecksum,
                backgroundDownloadAuthorization: bgGrant
            )
        } else {
            plan = nil
        }
        return try ResourceAvatarAccess(
            mediaID: mediaID,
            variantID: variantID,
            version: wire.version,
            checksum: checksum,
            byteCount: wire.byteCount,
            plan: plan
        )
    }

    private static func requireUUID<T: IdentifierTag>(_ type: Identifier<T>.Type, _ bytes: Data) throws -> Identifier<T> {
        do {
            return try Identifier<T>(wireBytes: bytes)
        } catch {
            throw ResourceValidationError.invalidPresentationLease
        }
    }

    private static func requireRevision(_ raw: UInt64) throws -> ProfileRevision {
        guard let revision = ProfileRevision(rawValue: raw) else {
            throw ResourceValidationError.invalidPresentationLease
        }
        return revision
    }
}
