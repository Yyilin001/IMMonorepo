import IMServerApplication
import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

// Each family owns protobuf conversion for its commands. The outer handler owns
// dispatch, the common error map, telemetry and Gateway admission.
/// This attempt was refused or rolled back, so the client can keep its current action.
struct GatewayMessageDeferredFailure: Error {
    let identity: OperationIdentity
    let fingerprint: OperationFingerprint
    let disposition: MessageSendFailureDisposition
    let reason: RoomFailureReason

    init?(identity: OperationIdentity, fingerprint: OperationFingerprint, failure: RoomCallFailure) {
        switch failure {
        case .notAccepted(let reason): self.reason = reason; disposition = .notAccepted
        case .rolledBack(let reason): self.reason = reason; disposition = .rolledBack
        case .outcomeUnknown: return nil
        }
        switch reason {
        case .staleActivation, .notReady, .retired, .authorityLost, .unavailable,
             .overloaded, .roomCapacityExhausted, .deadlineExceeded:
            self.identity = identity
            self.fingerprint = fingerprint
        case .cancelled, .notFound, .forbidden, .invalidRequest, .unsupportedVersion, .idempotencyConflict:
            return nil
        }
    }
}

struct GatewayMessageCommands: Sendable {
    let messageSendOperations: any GatewayMessageSendOperationHandling
    let messageLimits: MessageCommandLimits
    let conversationCapabilities: any GatewayConversationCapabilitiesHandling
    func send(_ wire: IMMessageSendOperation, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        let command = try MessageSendOperationWireCodec.decode(command: wire, limits: messageLimits)
        let operationIdentity = try command.identity
        guard operationIdentity.accountID == identity.userID,
              command.command.senderUserID == identity.userID,
              case .room(let roomID) = operationIdentity.scope,
              roomID == command.command.roomID else { return gatewayErrorEnvelope(code: "FORBIDDEN", retryable: false) }
        SendPathTrace.current?.setOperation(try command.identity.operation.rawOperationID)
        SendPathTrace.current?.mark("gateway_send_dispatch")
        defer { SendPathTrace.current?.mark("gateway_send_return") }
        let operationFingerprint = try command.fingerprint
        let result: MessageSendOperationRecoveryResult
        do { result = try await messageSendOperations.sendOperation(command) }
        catch let failure as RoomCallFailure {
            if let deferred = GatewayMessageDeferredFailure(identity: operationIdentity,
                fingerprint: operationFingerprint, failure: failure) {
                throw deferred
            }
            throw failure
        }
        var response = IMEnvelope()
        response.messageSendOperationResult = try MessageSendOperationWireCodec.encode(result: result)
        return response
    }

    func recover(_ wire: IMMessageSendOperationRecover, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        let request = try MessageSendOperationWireCodec.decode(recovery: wire)
        guard request.identity.accountID == identity.userID,
              case .room = request.identity.scope else { return gatewayErrorEnvelope(code: "FORBIDDEN", retryable: false) }
        let result: MessageSendOperationRecoveryResult
        do { result = try await messageSendOperations.recoverSendOperation(request) }
        catch let failure as RoomCallFailure {
            if let deferred = GatewayMessageDeferredFailure(identity: request.identity,
                fingerprint: request.fingerprint, failure: failure) {
                throw deferred
            }
            throw failure
        }
        var response = IMEnvelope()
        response.messageSendOperationResult = try MessageSendOperationWireCodec.encode(result: result)
        return response
    }
    func handleConversationState(_ request: IMSetConversationState, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        guard let revision=PersonalPreferenceRevision(rawValue:request.expectedRevision) else { return gatewayErrorEnvelope(code:"INVALID_ARGUMENT",retryable:false) }
        let command=try ConversationStateCommand(operationID:.init(wireBytes: request.operationID),roomID:.init(wireBytes: request.roomID),isPinned:request.isPinned,isArchived:request.isArchived,muteUntil:request.muteUntilMs==0 ? nil:Date(timeIntervalSince1970:Double(request.muteUntilMs)/1000),expectedRevision:revision,firstSubmissionDeadlineMilliseconds:request.firstSubmissionDeadlineMs)
        var response=IMEnvelope();response.personalPreferenceReceipt=try personalPreferenceWire(await conversationCapabilities.setConversationState(actorUserID:identity.userID,command:command));return response
    }


    func personalPreferenceWire(_ receipt:PersonalPreferenceReceipt) throws -> IMPersonalPreferenceReceipt {
        guard let actorBytes = receipt.identity.accountID.wireBytes,
              let operationUUID = UUID(uuidString: receipt.identity.operation.rawOperationID) else {
            throw ConversationCapabilitiesStoreError.corruptPersistenceState
        }
        var wire=IMPersonalPreferenceReceipt();wire.actorUserID=actorBytes;wire.operationID=operationUUID.wireBytes
        switch receipt.identity.scope {
        case .room(let room):
            guard let roomBytes = room.wireBytes else { throw ConversationCapabilitiesStoreError.corruptPersistenceState }
            wire.roomID=roomBytes;wire.kind = .conversationState
        default:throw ConversationCapabilitiesStoreError.corruptPersistenceState }
        wire.fingerprintVersion=UInt32(receipt.fingerprint.version);wire.fingerprint=receipt.fingerprint.digest;wire.resolvedAtMs=receipt.resolvedAtMilliseconds
        switch receipt.outcome {
        case .closed:wire.closed=true
        case .rejected(let rejection):
            var value=IMPersonalPreferenceRejection()
            switch rejection {case .revisionConflict(let current):value.reason = .revisionConflict;value.currentRevision=current.rawValue
            case .permissionDenied:value.reason = .permissionDenied;case .notFound:value.reason = .notFound;case .expiredUnsubmitted:value.reason = .expiredUnsubmitted}
            wire.rejected=value
        case .committed(.conversationState(let value)):
            guard let valueRoomBytes = value.roomID.wireBytes else { throw ConversationCapabilitiesStoreError.corruptPersistenceState }
            var result=IMConversationStateSet();result.roomID=valueRoomBytes;result.isPinned=value.isPinned;result.isArchived=value.isArchived
            result.muteUntilMs=try value.muteUntil.map(gatewayMilliseconds) ?? 0;result.updatedAtMs=try gatewayMilliseconds(value.updatedAt);result.revision=value.revision.rawValue;wire.conversationState=result
        }
        return wire
    }
}

struct GatewayReceiptCommands: Sendable {
    let readReceipt: any GatewayReadReceiptHandling
    func handleReadReceipt(_ request: IMRecordReadReceipt, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        let outcome: ReadReceiptOutcome
        do {
            outcome = try await readReceipt.record(.init(roomID: try .init(wireBytes: request.roomID), actorUserID: identity.userID, operationID: try .init(wireBytes: request.operationID), readThroughRoomSequence: request.readThroughRoomSequence))
        } catch RoomReceiptAdmissionError.serverBusy {
            return gatewayErrorEnvelope(code: "SERVER_BUSY", retryable: true)
        }
        switch outcome {
        case .recorded(let result), .idempotent(let result):
            guard let roomBytes = result.roomID.wireBytes, let userBytes = result.userID.wireBytes else {
                throw ReadReceiptStoreError.corruptPersistenceState
            }
            var response = IMEnvelope(); response.readReceiptRecorded = .init()
            response.readReceiptRecorded.roomID = roomBytes
            response.readReceiptRecorded.userID = userBytes
            response.readReceiptRecorded.readThroughRoomSequence = result.readThroughRoomSequence
            response.readReceiptRecorded.recordedAtMs = try gatewayMilliseconds(result.recordedAt)
            return response
        case .idempotencyConflict: return gatewayErrorEnvelope(code: "IDEMPOTENCY_CONFLICT", retryable: false)
        }
    }

    func handleReadReceiptReaders(_ request: IMListReadReceiptReaders, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        guard request.pageSize > 0, request.pageSize <= 100, request.cursor.utf8.count <= 512 else {
            return gatewayErrorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        }
        let page = try await readReceipt.readers(
            roomID: try .init(wireBytes: request.roomID),
            messageID: try .init(wireBytes: request.messageID),
            actorUserID: identity.userID,
            cursor: request.cursor.isEmpty ? nil : request.cursor,
            pageSize: Int(request.pageSize)
        )
        guard let roomBytes = page.roomID.wireBytes, let messageBytes = page.messageID.wireBytes else {
            throw ReadReceiptStoreError.corruptPersistenceState
        }
        var response = IMEnvelope(); response.readReceiptReadersPage = .init()
        response.readReceiptReadersPage.roomID = roomBytes
        response.readReceiptReadersPage.messageID = messageBytes
        response.readReceiptReadersPage.nextCursor = page.nextCursor ?? ""
        response.readReceiptReadersPage.readers = try page.readers.map { reader in
            guard let userBytes = reader.userID.wireBytes else {
                throw ReadReceiptStoreError.corruptPersistenceState
            }
            var wire = IMReadReceiptReader(); wire.userID = userBytes
            return wire
        }
        return response
    }
}

struct GatewayRoomQueryCommands: Sendable {
    let groupRolePolicyBaseline: any GroupRolePolicyBaselineReading
    let membershipDirectory: any GatewayRoomMembershipDirectoryHandling
    func handleGroupRolePolicyBaseline(_ request: IMGetGroupRolePolicyBaseline, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        guard let roomUUID = try? UUID(wireBytes: request.roomID) else { return gatewayErrorEnvelope(code: "INVALID_ARGUMENT", retryable: false) }
        let value: GroupRolePolicyBaseline
        do {
            value = try await groupRolePolicyBaseline.readRolePolicyBaseline(roomID: .init(uuid: roomUUID), actorUserID: identity.userID)
        } catch GroupRolePolicyBaselineError.actorNotMember {
            return gatewayErrorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch GroupRolePolicyBaselineError.roomNotFound, RoomShardRouteError.roomNotFound {
            return gatewayErrorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch RoomShardRouteError.routeConflict {
            return gatewayErrorEnvelope(code: "ROOM_OWNER_CHANGED", retryable: true, retryAfter: 1)
        } catch GroupRolePolicyBaselineError.corruptPersistenceState, RoomShardRouteError.corruptPersistenceState, RoomShardStorageRegistryError.unknownShardID {
            return gatewayErrorEnvelope(code: "UNAVAILABLE", retryable: true, retryAfter: 1)
        }
        guard value.roomID == RoomID(uuid: roomUUID), let roomBytes = value.roomID.wireBytes else {
            return gatewayErrorEnvelope(code: "UNAVAILABLE", retryable: true, retryAfter: 1)
        }
        var response = IMEnvelope()
        response.groupRolePolicyBaseline.roomID = roomBytes
        response.groupRolePolicyBaseline.permissionRevision = value.permissionRevision
        response.groupRolePolicyBaseline.membershipRevision = value.membershipRevision
        response.groupRolePolicyBaseline.roomSequence = value.roomSequence
        response.groupRolePolicyBaseline.policies = [(RoomMembershipRole.admin, value.adminPermissions), (.member, value.memberPermissions)].map { role, permissions in
            var policy = IMGroupRolePolicy()
            policy.role = RealtimeWirePrimitivesCodec.encode(role: role)
            policy.permissions = permissions.sorted { $0.rawValue < $1.rawValue }.map(RealtimeWirePrimitivesCodec.encode(permission:))
            return policy
        }
        return response
    }

    func handleListRoomMembers(_ request: IMListRoomMembers, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        let page = try await membershipDirectory.list(.init(
            roomID: try .init(wireBytes: request.roomID),
            actorUserID: identity.userID,
            cursor: request.cursor.isEmpty ? nil : request.cursor,
            pageSize: Int(request.pageSize)
        ))
        guard let roomBytes = page.roomID.wireBytes else {
            throw RoomMembershipDirectoryError.corruptPersistenceState
        }
        var response = IMEnvelope(); response.roomMembersPage = .init()
        response.roomMembersPage.roomID = roomBytes
        response.roomMembersPage.membershipRevision = page.membershipRevision
        response.roomMembersPage.nextCursor = page.nextCursor ?? ""
        response.roomMembersPage.actorRole = RealtimeWirePrimitivesCodec.encode(role: page.actorRole)
        response.roomMembersPage.members = try page.entries.map { entry in
            guard let userBytes = entry.userID.wireBytes else {
                throw RoomMembershipDirectoryError.corruptPersistenceState
            }
            var member = IMRoomMember()
            member.userID = userBytes
            member.role = RealtimeWirePrimitivesCodec.encode(role: entry.role)
            return member
        }
        return response
    }
}

struct GatewayLiveActivityCommands: Sendable {
    let liveActivity: any GatewayLiveActivityHandling
    let now: @Sendable () -> Date
    func handleGetLiveActivityPreferences(identity: AuthenticatedConnection) async throws -> IMEnvelope {
        let preferences = try await liveActivity.preferences(userID: identity.userID, now: now())
        var response = IMEnvelope(); response.liveActivityPreferences = .init()
        response.liveActivityPreferences.allowsOnlinePresence = preferences.allowsOnlinePresence
        response.liveActivityPreferences.allowsTypingIndicators = preferences.allowsTypingIndicators
        response.liveActivityPreferences.updatedAtMs = try gatewayMilliseconds(preferences.updatedAt)
        return response
    }

    func handleSubscribePresence(_ request: IMSubscribePresence, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        let presence = try await liveActivity.presence(roomID: .init(wireBytes: request.roomID), viewerUserID: identity.userID, now: now())
        guard let roomBytes = presence.roomID.wireBytes, let targetBytes = presence.targetUserID.wireBytes else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        var response = IMEnvelope(); response.presenceSubscribed = .init()
        response.presenceSubscribed.roomID = roomBytes
        response.presenceSubscribed.targetUserID = targetBytes
        response.presenceSubscribed.isOnline = presence.isOnline
        response.presenceSubscribed.expiresAtMs = try gatewayMilliseconds(presence.expiresAt)
        return response
    }

    func handleSubscribeTyping(_ request: IMSubscribeTyping, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        try await liveActivity.authorizeTyping(roomID: .init(wireBytes: request.roomID), actorUserID: identity.userID, now: now())
        return gatewaySuccessEnvelope()
    }

    func handleTypingState(_ request: IMSetTypingState, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        try await liveActivity.authorizeTyping(roomID: .init(wireBytes: request.roomID), actorUserID: identity.userID, now: now())
        return gatewaySuccessEnvelope()
    }
}

struct GatewaySyncCommands: Sendable {
    let sync: SyncService
    func handlePull(_ request: IMSyncPull, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        guard request.hasLocalGeneration, request.hasAppliedSequence,
              request.localGeneration > 0, request.localGeneration <= UInt64(Int64.max),
              request.appliedSequence <= UInt64(Int64.max) else { throw SyncServiceError.invalidRequest }
        let position = PersonalSyncPosition(generation: request.localGeneration, appliedSequence: request.appliedSequence)
        let token = request.syncToken.isEmpty ? nil : try SyncToken(request.syncToken)
        switch try await sync.pull(userID: identity.userID, deviceID: identity.deviceID, syncToken: token, requestedMaxRecords: Int(request.maxRecords), position: position, requireSnapshot: request.requireSnapshot) {
        case .ready(let generation, let records, let nextToken, let receipt, let hasMore):
            var response = IMEnvelope(); response.syncBatch = .init(); response.syncBatch.generation = generation
            response.syncBatch.records = try records.map { record in
                guard let eventBytes = record.sourceEventID.wireBytes,
                      let wirePayload = try? IMPersonalSyncPayload(serializedBytes: record.payload),
                      !wirePayload.isOutboxOnlyCandidate,
                      wirePayload.kind != nil
                else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                var value = IMSyncRecord()
                value.userSyncSequence = record.sequence
                value.sourceEventID = eventBytes
                value.payload = wirePayload
                return value
            }
            response.syncBatch.nextSyncToken = nextToken.rawValue; response.syncBatch.syncReceipt = receipt.rawValue; response.syncBatch.hasMore_p = hasMore; response.syncBatch.capabilityProfile = identity.capabilityProfile
            return response
        case .resetRequired(let snapshotID, let generation, let base, let expiry):
            guard let snapshotBytes = snapshotID.wireBytes else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            var response = IMEnvelope(); response.resetRequired = .init(); response.resetRequired.snapshotID = snapshotBytes; response.resetRequired.generation = generation; response.resetRequired.baseUserSyncSequence = base; response.resetRequired.expiresAtMs = try gatewayMilliseconds(expiry)
            return response
        case .resetPreparing(_, _, let retryAfter):
            // 线路协议只传输整秒数；向上取整，避免客户端在存储要求的间隔结束前重试。
            guard retryAfter >= 0,
                  let seconds = UInt32(exactly: retryAfter.rounded(.up)) else {
                return gatewayErrorEnvelope(code: "UNAVAILABLE", retryable: true)
            }
            return gatewayErrorEnvelope(code: "RESET_PREPARING", retryable: true, retryAfter: Int(seconds))
        }
    }

    func handleSnapshotManifest(_ request: IMSyncSnapshot, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        let manifest = try await sync.fetchSnapshotManifest(userID: identity.userID, deviceID: identity.deviceID, snapshotID: try .init(wireBytes: request.snapshotID), generation: request.generation)
        guard manifest.capabilityProfile == identity.capabilityProfile else {
            return gatewayErrorEnvelope(code: "UPGRADE_REQUIRED", retryable: false)
        }
        guard let snapshotBytes = manifest.snapshotID.wireBytes,
              let rootDigestBytes = try? SnapshotV3Digest.hexToWireBytes(manifest.rootDigest)
        else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        var response = IMEnvelope()
        response.snapshotManifest = .init()
        response.snapshotManifest.snapshotID = snapshotBytes
        response.snapshotManifest.generation = manifest.generation
        response.snapshotManifest.baseUserSyncSequence = manifest.baseSequence
        response.snapshotManifest.rootDigest = rootDigestBytes
        response.snapshotManifest.schemaVersion = manifest.schemaVersion
        response.snapshotManifest.capabilityProfile = manifest.capabilityProfile
        response.snapshotManifest.pageCount = manifest.pageCount
        response.snapshotManifest.totalItems = manifest.totalItems
        response.snapshotManifest.totalBytes = manifest.totalBytes
        response.snapshotManifest.nextSyncToken = manifest.nextSyncToken.rawValue
        response.snapshotManifest.syncReceipt = manifest.receipt.rawValue
        response.snapshotManifest.expiresAtMs = try gatewayMilliseconds(manifest.expiresAt)
        return response
    }

    func handleSnapshotPage(_ request: IMSnapshotPagePull, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        let requestedRootDigest = try SnapshotV3Digest.wireBytesToHex(request.rootDigest)
        let page = try await sync.fetchSnapshotPage(userID: identity.userID, deviceID: identity.deviceID, snapshotID: try .init(wireBytes: request.snapshotID), generation: request.generation, rootDigest: requestedRootDigest, index: request.pageIndex)
        guard let snapshotBytes = page.snapshotID.wireBytes,
              let rootDigestBytes = try? SnapshotV3Digest.hexToWireBytes(page.rootDigest),
              let pageDigestBytes = try? SnapshotV3Digest.hexToWireBytes(page.digest),
              let firstKind = try? RealtimeWirePrimitivesCodec.encode(snapshotProjectionKind: page.firstKey.projectionKind),
              let lastKind = try? RealtimeWirePrimitivesCodec.encode(snapshotProjectionKind: page.lastKey.projectionKind)
        else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        var response = IMEnvelope()
        response.snapshotPage = .init()
        response.snapshotPage.snapshotID = snapshotBytes
        response.snapshotPage.generation = page.generation
        response.snapshotPage.rootDigest = rootDigestBytes
        response.snapshotPage.pageIndex = page.index
        response.snapshotPage.firstProjectionKind = firstKind
        response.snapshotPage.firstEntityKey = page.firstKey.entityKey
        response.snapshotPage.lastProjectionKind = lastKind
        response.snapshotPage.lastEntityKey = page.lastKey.entityKey
        response.snapshotPage.itemCount = page.itemCount
        response.snapshotPage.pageDigest = pageDigestBytes
        response.snapshotPage.payload = page.payload
        return response
    }
}


struct GatewayGroupEventCommands: Sendable {
    let groupEventLog: any GatewayGroupEventLogHandling
    let maximumGroupEventPagePayloadBytes: Int

    func handleGroupEventPull(_ request: IMGroupEventPull, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        let page = try await groupEventLog.pull(
            roomID: try .init(wireBytes: request.roomID),
            actorUserID: identity.userID,
            afterRoomSequence: request.afterRoomSequence,
            pageSize: Int(request.pageSize)
        )
        return try groupEventPageEnvelope(page)
    }

    func handleGroupEventTailPull(_ request: IMGroupEventTailPull, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        let page = try await groupEventLog.pullTail(
            roomID: try .init(wireBytes: request.roomID),
            actorUserID: identity.userID,
            beforeRoomSequence: request.beforeRoomSequence,
            pageSize: Int(request.pageSize)
        )
        guard let roomBytes = page.roomID.wireBytes else {
            throw GroupEventLogError.corruptPersistenceState
        }
        var response = IMEnvelope()
        response.requestID = .max
        response.protocolVersion = IMProtocolVersion.current
        response.groupEventTailPage = .init()
        response.groupEventTailPage.roomID = roomBytes
        response.groupEventTailPage.headRoomSequence = page.headRoomSequence
        response.groupEventTailPage.logTrimmedThroughRoomSequence = page.logTrimmedThroughRoomSequence

        // 若单页载荷超过单帧字节预算，从较旧端裁剪并保留最新尾部，确保首屏始终展示最新消息。
        var selected: [IMGroupEvent] = []
        selected.reserveCapacity(page.events.count)
        var eventFieldBytes = 0
        var truncatedOlder = false
        for entry in page.events.reversed() {
            let estimatedBytes = eventFieldBytes + groupEventRepeatedFieldBytes(roomSequence: entry.roomSequence, payloadByteCount: entry.payload.count)
            if !selected.isEmpty && estimatedBytes > maximumGroupEventPagePayloadBytes - 256 {
                truncatedOlder = true
                break
            }
            guard let sourceBytes = entry.sourceEventID.wireBytes,
                  let wirePayload = try? IMRoomEventPayload(serializedBytes: entry.payload),
                  wirePayload.kind != nil,
                  let payloadByteCount = try? wirePayload.serializedData().count
            else {
                throw GroupEventLogError.corruptPersistenceState
            }
            let candidateBytes = eventFieldBytes + groupEventRepeatedFieldBytes(roomSequence: entry.roomSequence, payloadByteCount: payloadByteCount)
            if !selected.isEmpty && candidateBytes > maximumGroupEventPagePayloadBytes - 256 {
                truncatedOlder = true
                break
            }
            var event = IMGroupEvent()
            event.sourceEventID = sourceBytes
            event.roomSequence = entry.roomSequence
            event.payload = wirePayload
            selected.append(event)
            eventFieldBytes = candidateBytes
        }
        selected.reverse()
        response.groupEventTailPage.events = selected
        // Preserve the scanned interval even when visibility filtering removed its endpoints.
        // Only frame truncation actually drops coverage from the older end.
        response.groupEventTailPage.oldestReturnedSequence = truncatedOlder
            ? (selected.first?.roomSequence ?? page.oldestReturnedSequence) : page.oldestReturnedSequence
        response.groupEventTailPage.newestReturnedSequence = page.newestReturnedSequence
        response.groupEventTailPage.hasOlder_p = page.hasOlder || truncatedOlder
        return response
    }

    func groupEventPageEnvelope(_ page: GroupEventLogPage) throws -> IMEnvelope {
        guard let roomBytes = page.roomID.wireBytes else {
            throw GroupEventLogError.corruptPersistenceState
        }
        var response = IMEnvelope()
        // 使用可能的最大请求 ID，让此处估算成为上界。
        // `GatewaySession` 会在最终 protobuf 编码前替换为实际请求 ID。
        response.requestID = .max
        response.protocolVersion = IMProtocolVersion.current
        response.groupEventPage = .init()
        response.groupEventPage.roomID = roomBytes
        var eventFieldBytes = 0
        var wireEvents: [IMGroupEvent] = []
        wireEvents.reserveCapacity(page.events.count)
        var nextRoomSequence = page.nextRoomSequence
        var hasMore = page.hasMore
        for (index, entry) in page.events.enumerated() {
            let candidateHasMore = page.hasMore || index < page.events.endIndex - 1
            let preliminaryEventFieldBytes = eventFieldBytes + groupEventRepeatedFieldBytes(roomSequence: entry.roomSequence, payloadByteCount: entry.payload.count)
            guard groupEventPageEnvelopeBytes(
                roomIDBytesCount: roomBytes.count,
                eventFieldBytes: preliminaryEventFieldBytes,
                nextRoomSequence: entry.roomSequence,
                hasMore: candidateHasMore,
                logTrimmedThroughRoomSequence: page.logTrimmedThroughRoomSequence
            ) <= maximumGroupEventPagePayloadBytes else {
                break
            }
            guard let sourceBytes = entry.sourceEventID.wireBytes,
                  let wirePayload = try? IMRoomEventPayload(serializedBytes: entry.payload),
                  wirePayload.kind != nil,
                  let payloadByteCount = try? wirePayload.serializedData().count
            else {
                throw GroupEventLogError.corruptPersistenceState
            }
            let candidateEventFieldBytes = eventFieldBytes + groupEventRepeatedFieldBytes(roomSequence: entry.roomSequence, payloadByteCount: payloadByteCount)
            guard groupEventPageEnvelopeBytes(
                roomIDBytesCount: roomBytes.count,
                eventFieldBytes: candidateEventFieldBytes,
                nextRoomSequence: entry.roomSequence,
                hasMore: candidateHasMore,
                logTrimmedThroughRoomSequence: page.logTrimmedThroughRoomSequence
            ) <= maximumGroupEventPagePayloadBytes else {
                break
            }

            var event = IMGroupEvent()
            event.sourceEventID = sourceBytes
            event.roomSequence = entry.roomSequence
            event.payload = wirePayload
            wireEvents.append(event)
            nextRoomSequence = entry.roomSequence
            hasMore = candidateHasMore
            eventFieldBytes = candidateEventFieldBytes
        }
        guard !wireEvents.isEmpty || page.events.isEmpty else {
            // 持久化事件不能迫使传输连接关闭。客户端无法靠重复同一游标恢复，
            // 因此应明确指出持久化数据不兼容，并保持连接。
            return gatewayErrorEnvelope(code: "GROUP_EVENT_TOO_LARGE", retryable: false)
        }

        response.groupEventPage.events = wireEvents
        response.groupEventPage.nextRoomSequence = nextRoomSequence
        response.groupEventPage.hasMore_p = hasMore
        // 保留裁剪的下界必须随页返回：客户端据此把房间标记为"历史不完整"，
        // 而不是静默地少几条。
        response.groupEventPage.logTrimmedThroughRoomSequence = page.logTrimmedThroughRoomSequence

        // 此估算器对当前 schema 是精确的，且已采用可能的最大请求 ID。
        // 此处不要序列化整个页面：`GatewaySession` 替换实际请求 ID 后，
        // 才进行唯一一次权威 protobuf 编码。载荷预算测试会编码最终帧，
        // 在 proto 演进时保护此估算逻辑。
        return response
    }


}

func gatewaySuccessEnvelope() -> IMEnvelope {
    var response = IMEnvelope()
    response.acknowledged = .init()
    return response
}

func gatewayErrorEnvelope(code: String, retryable: Bool, retryAfter: Int = 0, currentRevision: UInt64 = 0) -> IMEnvelope {
    var response = IMEnvelope()
    response.error = .init()
    guard let seconds = UInt32(exactly: retryAfter), currentRevision <= UInt64(Int64.max) else {
        response.error.code = "UNAVAILABLE"
        response.error.retryable = true
        return response
    }
    response.error.code = code
    response.error.retryable = retryable
    response.error.retryAfterSeconds = seconds
    response.error.currentRevision = currentRevision
    return response
}
