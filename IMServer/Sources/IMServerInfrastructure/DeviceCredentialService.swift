import IMServerApplication
import IMServerContracts
import Crypto
import FluentKit
import Foundation
import IMCore
import SQLKit

/// 有界重放结果使用的信封密钥。
///
/// 数据库只会收到经过认证的密文；该密钥属于部署机密材料，
/// 必须与令牌 HMAC 密钥分开提供。
public struct CredentialReplayEnvelopeKey: Sendable {
    private let rawBytes: Data

    public init(rawBytes: Data) throws {
        guard rawBytes.count == 32 else { throw DeviceCredentialServiceError.invalidConfiguration }
        self.rawBytes = rawBytes
    }

    public init(base64Encoded value: String) throws {
        guard let bytes = Data(base64Encoded: value) else { throw DeviceCredentialServiceError.invalidConfiguration }
        try self.init(rawBytes: bytes)
    }

    fileprivate func seal(_ plaintext: String, authenticating context: Data) throws -> String {
        let box = try ChaChaPoly.seal(Data(plaintext.utf8), using: SymmetricKey(data: rawBytes), authenticating: context)
        return box.combined.base64EncodedString()
    }

    fileprivate func open(_ ciphertext: String, authenticating context: Data) throws -> String {
        guard let combined = Data(base64Encoded: ciphertext) else { throw DeviceCredentialServiceError.malformedPersistence }
        let box = try ChaChaPoly.SealedBox(combined: combined)
        let plaintext = try ChaChaPoly.open(box, using: SymmetricKey(data: rawBytes), authenticating: context)
        guard let result = String(data: plaintext, encoding: .utf8), !result.isEmpty else {
            throw DeviceCredentialServiceError.malformedPersistence
        }
        return result
    }
}

public struct OpaqueCredentialGenerator: Sendable {
    private let makeToken: @Sendable () -> String

    public init() {
        self.makeToken = Self.secureToken
    }

    public init(makeToken: @escaping @Sendable () -> String) {
        self.makeToken = makeToken
    }

    fileprivate func next() -> String { makeToken() }

    private static func secureToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        return bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// 基于 PostgreSQL 的设备认证服务。
///
/// 每次成功注册或轮换都会在向受信调用方返回明文之前，
/// 原子地保存生效令牌摘要、刷新设备族状态与加密后的重放结果。
public struct PostgresDeviceCredentialService: DeviceCredentialIssuing, Sendable {
    private let database: any Database
    private let tokenHMACKey: AccessTokenHMACKey
    private let replayEnvelopeKey: CredentialReplayEnvelopeKey
    private let tokenGenerator: OpaqueCredentialGenerator
    private let now: @Sendable () -> Date
    private let accessTokenLifetime: TimeInterval
    private let refreshCredentialLifetime: TimeInterval
    private let sessionIdleLifetime: TimeInterval
    private let maximumSessionLifetime: TimeInterval?
    private let replayWindow: TimeInterval
    private let registrationPolicy: DeviceRegistrationPolicy

    public init(
        database: any Database,
        tokenHMACKey: AccessTokenHMACKey,
        replayEnvelopeKey: CredentialReplayEnvelopeKey,
        tokenGenerator: OpaqueCredentialGenerator = .init(),
        accessTokenLifetime: TimeInterval = 15 * 60,
        refreshCredentialLifetime: TimeInterval = 90 * 24 * 60 * 60,
        sessionIdleLifetime: TimeInterval = 90 * 24 * 60 * 60,
        replayWindow: TimeInterval = 10 * 60,
        maximumSessionLifetime: TimeInterval? = nil,
        registrationPolicy: DeviceRegistrationPolicy = .standard,
        now: @escaping @Sendable () -> Date = Date.init
    ) throws {
        guard accessTokenLifetime > 0, refreshCredentialLifetime > 0, replayWindow > 0,
              accessTokenLifetime.isFinite, refreshCredentialLifetime.isFinite, replayWindow.isFinite,
              sessionIdleLifetime.isFinite, sessionIdleLifetime >= 1, sessionIdleLifetime <= 366 * 86_400
        else { throw DeviceCredentialServiceError.invalidConfiguration }
        if let maximumSessionLifetime {
            guard maximumSessionLifetime.isFinite,
                  maximumSessionLifetime >= 1,
                  maximumSessionLifetime <= 366 * 86_400
            else { throw DeviceCredentialServiceError.invalidConfiguration }
        }
        self.database = database
        self.tokenHMACKey = tokenHMACKey
        self.replayEnvelopeKey = replayEnvelopeKey
        self.tokenGenerator = tokenGenerator
        self.accessTokenLifetime = accessTokenLifetime
        self.refreshCredentialLifetime = refreshCredentialLifetime
        self.sessionIdleLifetime = sessionIdleLifetime
        self.maximumSessionLifetime = maximumSessionLifetime
        self.replayWindow = replayWindow
        self.registrationPolicy = registrationPolicy
        self.now = now
    }

    public func register(_ request: TrustedDeviceRegistration) async throws -> DeviceRegistrationOutcome {
        try await register(request, cancellation: nil)
    }

    public func register(_ request: CancellableDeviceRegistration) async throws -> DeviceRegistrationOutcome {
        try await register(request.registration, cancellation: request.cancellation)
    }

    private func register(_ request: TrustedDeviceRegistration, cancellation: DeviceRegistrationCancellation?) async throws -> DeviceRegistrationOutcome {
        guard postgresTimestampCanEncode(now()) else { throw DeviceCredentialServiceError.unavailable }
        let unusedTicketEntropy = tokenGenerator.next()
        let refreshCredential = tokenGenerator.next()
        guard !unusedTicketEntropy.isEmpty, !refreshCredential.isEmpty else { throw DeviceCredentialServiceError.unavailable }
        let committed: (outcome: DeviceRegistrationOutcome, control: (UUID, UUID, Int64)?) = try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw DeviceCredentialServiceError.unavailable }
            let userUUID = try persistenceUUID(request.userID, invalid: DeviceCredentialServiceError.malformedPersistence)
            let deviceUUID = try persistenceUUID(request.deviceID, invalid: DeviceCredentialServiceError.malformedPersistence)
            let metadata = try normalizedMetadata(request.metadata)
            if let cancellation { try await PostgresDeviceRegistrationCancellationService.lock(sql, request: cancellation) }
            try await lockAccountState(sql, userID: userUUID)
            if let revision = request.credentialRevision {
                guard try await sql.raw("SELECT 1 FROM im.account_password_credentials WHERE user_id = \(bind: userUUID) AND credential_revision = \(bind: revision)").first() != nil else { return (.deviceUnavailable, nil) }
            }
            guard !(try await isAccountDisabled(sql, userID: userUUID)) else { return (.deviceUnavailable, nil) }
            // 特殊账号只可通过可信服务边界操作。
            // 绝不能签发可让它通过公共网关使用的客户端或设备凭据。
            guard !(try await isSpecialAccount(sql, userID: userUUID)) else { return (.deviceUnavailable, nil) }
            try await lock(sql, key: "register:" + deviceUUID.uuidString)

            let existingDevice = try await sql.raw("SELECT user_id, created_at, revoked_at, session_expires_at FROM im.auth_devices WHERE device_id = \(bind: deviceUUID) FOR UPDATE").first(decoding: DeviceRow.self)
            // 等锁期间可能发生时钟校正。以此次新观测为权威，
            // 并在绑定前校验它。
            let issuedAt = now()
            guard postgresTimestampCanEncode(issuedAt) else { throw DeviceCredentialServiceError.unavailable }
            if let cancellation, try await !PostgresDeviceRegistrationCancellationService.permitsIssuance(sql, request: cancellation, at: issuedAt) {
                return (.deviceUnavailable, nil)
            }
            if let prior = try await credentialOperation(sql, deviceID: deviceUUID, operationID: request.operationID) {
                guard prior.operationKind == "registration", prior.userID == userUUID, prior.requestRefreshHMAC == nil else {
                    return (.idempotencyConflict, nil)
                }
                guard let existingDevice, existingDevice.userID == userUUID, existingDevice.revokedAt == nil, existingDevice.sessionExpiresAt > issuedAt else { return (.deviceUnavailable, nil) }
                guard prior.replayExpiresAt > issuedAt else { return (.idempotencyConflict, nil) }
                if let cancellation, try await !PostgresDeviceRegistrationCancellationService.ownsReplay(sql, request: cancellation, userID: userUUID) {
                    return (.idempotencyConflict, nil)
                }
                return (.idempotent(try credentials(from: prior, request: request)), nil)
            }

            let initialWindow = maximumSessionLifetime.map { min(sessionIdleLifetime, $0) } ?? sessionIdleLifetime
            let isNewDevice: Bool
            let sessionExpiresAt: Date
            if let existing = existingDevice {
                guard existing.userID == userUUID, existing.revokedAt == nil, existing.sessionExpiresAt > issuedAt else { return (.deviceUnavailable, nil) }
                guard try await sql.raw("SELECT 1 FROM im.device_refresh_sessions WHERE device_id = \(bind: deviceUUID) FOR UPDATE").first() == nil else {
                    return (.idempotencyConflict, nil)
                }
                let baseCreatedAt = existing.createdAt ?? issuedAt
                if let maximumSessionLifetime {
                    sessionExpiresAt = min(existing.sessionExpiresAt, baseCreatedAt.addingTimeInterval(maximumSessionLifetime))
                } else {
                    sessionExpiresAt = min(existing.sessionExpiresAt, issuedAt.addingTimeInterval(initialWindow))
                }
                isNewDevice = false
            } else {
                guard try await activeDeviceCount(sql, userID: userUUID, at: issuedAt) < registrationPolicy.maximumActiveDevices else {
                    return (.activeDeviceLimitReached, nil)
                }
                if let retryAfter = try await newDeviceRegistrationRetryAfter(sql, userID: userUUID, now: issuedAt) {
                    return (.rateLimited(retryAfterSeconds: retryAfter), nil)
                }
                sessionExpiresAt = issuedAt.addingTimeInterval(initialWindow)
                isNewDevice = true
            }

            let deadlines = try credentialDeadlines(issuedAt: issuedAt, sessionExpiresAt: sessionExpiresAt)
            if isNewDevice {
                try await sql.raw("INSERT INTO im.auth_devices (user_id, device_id, display_name, platform, last_active_at, created_at, session_expires_at) VALUES (\(bind: userUUID), \(bind: deviceUUID), \(bind: metadata.displayName), \(bind: metadata.platform), \(bind: issuedAt), \(bind: issuedAt), \(bind: sessionExpiresAt))").run()
            } else {
                let maximumDeadline = (existingDevice?.createdAt ?? issuedAt).addingTimeInterval(initialWindow)
                let sessionLimit = postgresTimestampCanEncode(maximumDeadline) ? maximumDeadline : nil
                try await sql.raw("UPDATE im.auth_devices SET display_name = \(bind: metadata.displayName), platform = \(bind: metadata.platform), last_active_at = GREATEST(last_active_at, \(bind: issuedAt)), session_expires_at = LEAST(session_expires_at, \(bind: sessionLimit)::timestamptz) WHERE user_id = \(bind: userUUID) AND device_id = \(bind: deviceUUID)").run()
            }

            let capability = try await PostgresDeviceSessionService.issueRevocationCapability(on: sql, userID: request.userID, deviceID: request.deviceID, at: issuedAt)
            try await insertNewRefreshSession(
                sql,
                userID: userUUID,
                deviceID: deviceUUID,
                refreshCredential: refreshCredential,
                issuedAt: issuedAt,
                refreshExpiresAt: deadlines.refreshExpiresAt
            )
            let controlVersion = try await currentDeviceControlVersion(sql, userID: userUUID, deviceID: deviceUUID)
            let effectiveAccessExpiresAt = min(deadlines.accessExpiresAt, sessionExpiresAt)
            let (accessToken, alignedAccessExpiresAt) = try issueAccessTicket(
                userID: request.userID,
                deviceID: request.deviceID,
                issuedAt: issuedAt,
                expiresAt: effectiveAccessExpiresAt,
                credentialControlVersion: controlVersion
            )
            let credentials = try makeCredentials(
                userID: request.userID,
                deviceID: request.deviceID,
                accessToken: accessToken,
                accessExpiresAt: alignedAccessExpiresAt,
                refreshCredential: refreshCredential,
                capability: capability
            )
            try await insertOperation(sql, kind: "registration", requestRefreshHMAC: nil, operationID: request.operationID, credentials: credentials, issuedAt: issuedAt, replayExpiresAt: deadlines.replayExpiresAt)
            if let cancellation {
                try await PostgresDeviceRegistrationCancellationService.bindIssuedSession(sql, request: cancellation, userID: userUUID, at: issuedAt)
            }
            if isNewDevice {
                try await recordSuccessfulNewDeviceRegistration(sql, userID: userUUID, now: issuedAt)
            }
            return (.issued(credentials), (userUUID, deviceUUID, controlVersion))
        }
        if let control = committed.control {
            SessionRevocationFloorCache.recordControlVersion(userID: control.0, deviceID: control.1, controlVersion: control.2)
        }
        return committed.outcome
    }

    public func refresh(_ request: DeviceCredentialRefresh) async throws -> DeviceCredentialRefreshOutcome {
        guard postgresTimestampCanEncode(now()) else { throw DeviceCredentialServiceError.unavailable }
        let unusedTicketEntropy = tokenGenerator.next()
        let refreshCredential = tokenGenerator.next()
        guard !unusedTicketEntropy.isEmpty, !refreshCredential.isEmpty else { throw DeviceCredentialServiceError.unavailable }
        let committed: (outcome: DeviceCredentialRefreshOutcome, revokedDeviceID: UUID?, control: (UUID, UUID, Int64)?) = try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw DeviceCredentialServiceError.unavailable }
            let userUUID = try persistenceUUID(request.userID, invalid: DeviceCredentialServiceError.malformedPersistence)
            let deviceUUID = try persistenceUUID(request.deviceID, invalid: DeviceCredentialServiceError.malformedPersistence)
            let incomingRefreshHMAC = tokenHMACKey.digest(request.refreshCredential)
            try await lockAccountState(sql, userID: userUUID)
            var issuedAt = now()
            guard postgresTimestampCanEncode(issuedAt) else { throw DeviceCredentialServiceError.unavailable }
            guard !(try await isAccountDisabled(sql, userID: userUUID)) else {
                try await revokeDevice(sql, userID: userUUID, deviceID: deviceUUID, at: issuedAt)
                return (.terminalRejection, deviceUUID, nil)
            }
            guard !(try await isSpecialAccount(sql, userID: userUUID)) else {
                try await revokeDevice(sql, userID: userUUID, deviceID: deviceUUID, at: issuedAt)
                return (.terminalRejection, deviceUUID, nil)
            }
            try await lock(sql, key: "refresh:" + deviceUUID.uuidString)
            let device = try await sql.raw("SELECT user_id, created_at, revoked_at, session_expires_at FROM im.auth_devices WHERE device_id = \(bind: deviceUUID) FOR UPDATE").first(decoding: DeviceRow.self)
            // 每取得一把可能延迟过期判断的锁后，都重新读取时间；
            // 响应和所有轮换写入使用同一新观测值。
            issuedAt = now()
            guard postgresTimestampCanEncode(issuedAt) else { throw DeviceCredentialServiceError.unavailable }
            guard let device,
                  device.userID == userUUID, device.revokedAt == nil, device.sessionExpiresAt > issuedAt
            else { return (.terminalRejection, nil, nil) }

            guard let capability = try await PostgresDeviceSessionService.matchingRevocationCapability(
                on: sql, userID: request.userID, deviceID: request.deviceID, credential: request.revocationCredential
            ) else { return (.terminalRejection, nil, nil) }

            if let prior = try await credentialOperation(sql, deviceID: deviceUUID, operationID: request.operationID) {
                guard prior.operationKind == "refresh",
                      prior.userID == userUUID,
                      prior.requestRefreshHMAC == incomingRefreshHMAC
                else {
                    // 操作 ID 冲突本身不能证明凭据持有或重复使用。
                    // 单独保留的已消耗摘要仍可能证明该值属于同一凭据族。
                    if try await isConsumedRefreshCredential(
                        sql,
                        userID: userUUID,
                        deviceID: deviceUUID,
                        refreshHMAC: incomingRefreshHMAC
                    ) {
                        try await revokeDevice(
                            sql,
                            userID: userUUID,
                            deviceID: deviceUUID,
                            at: issuedAt
                        )
                        return (.terminalRejection, deviceUUID, nil)
                    }
                    return (.terminalRejection, nil, nil)
                }
                guard prior.replayExpiresAt > issuedAt else {
                    // 已知此摘要触发过该凭据族的轮换，
                    // 但有界加密响应已无法重放。
                    try await revokeDevice(sql, userID: userUUID, deviceID: deviceUUID, at: issuedAt)
                    return (.terminalRejection, deviceUUID, nil)
                }
                return (.idempotent(try credentials(from: prior, request: request)), nil, nil)
            }

            guard let session = try await sql.raw("SELECT family_generation, refresh_hmac, expires_at, revoked_at FROM im.device_refresh_sessions WHERE device_id = \(bind: deviceUUID) FOR UPDATE").first(decoding: RefreshSessionRow.self),
                  session.revokedAt == nil,
                  session.expiresAt > issuedAt
            else { return (.terminalRejection, nil, nil) }

            guard session.refreshHMAC == incomingRefreshHMAC else {
                if try await isConsumedRefreshCredential(
                    sql,
                    userID: userUUID,
                    deviceID: deviceUUID,
                    refreshHMAC: incomingRefreshHMAC
                ) {
                    // 判定请求重复使用刷新令牌，需要轮换历史作为证据。
                    // 未知随机值仍统一拒绝，且不改变状态。
                    try await revokeDevice(sql, userID: userUUID, deviceID: deviceUUID, at: issuedAt)
                    return (.terminalRejection, deviceUUID, nil)
                }
                return (.terminalRejection, nil, nil)
            }

            guard session.familyGeneration > 0 else { throw DeviceCredentialServiceError.malformedPersistence }
            let (nextGeneration, generationOverflow) = session.familyGeneration.addingReportingOverflow(1)
            guard !generationOverflow else { throw DeviceCredentialServiceError.unavailable }
            let slidSessionExpiresAt = try slidSessionDeadline(
                deviceCreatedAt: device.createdAt,
                currentExpiresAt: device.sessionExpiresAt,
                issuedAt: issuedAt
            )
            let deadlines = try credentialDeadlines(issuedAt: issuedAt, sessionExpiresAt: slidSessionExpiresAt)
            try await sql.raw("INSERT INTO im.device_refresh_token_history (user_id, device_id, family_generation, refresh_hmac, consumed_at, expires_at) VALUES (\(bind: userUUID), \(bind: deviceUUID), \(bind: session.familyGeneration), \(bind: session.refreshHMAC), \(bind: issuedAt), \(bind: session.expiresAt))").run()
            try await sql.raw("UPDATE im.device_refresh_sessions SET refresh_hmac = \(bind: tokenHMACKey.digest(refreshCredential)), family_generation = \(bind: nextGeneration), issued_at = \(bind: issuedAt), expires_at = \(bind: deadlines.refreshExpiresAt) WHERE device_id = \(bind: deviceUUID)").run()
            let renewedCapability = try await PostgresDeviceSessionService.renewSessionAndRevocationCapability(
                on: sql,
                userID: request.userID,
                deviceID: request.deviceID,
                credential: capability.credential,
                activeAt: issuedAt,
                newSessionExpiresAt: slidSessionExpiresAt
            )
            let controlVersion = try await currentDeviceControlVersion(sql, userID: userUUID, deviceID: deviceUUID)
            let effectiveAccessExpiresAt = min(deadlines.accessExpiresAt, slidSessionExpiresAt)
            let (accessToken, alignedAccessExpiresAt) = try issueAccessTicket(
                userID: request.userID,
                deviceID: request.deviceID,
                issuedAt: issuedAt,
                expiresAt: effectiveAccessExpiresAt,
                credentialControlVersion: controlVersion
            )
            let credentials = try makeCredentials(
                userID: request.userID,
                deviceID: request.deviceID,
                accessToken: accessToken,
                accessExpiresAt: alignedAccessExpiresAt,
                refreshCredential: refreshCredential,
                capability: renewedCapability
            )
            try await insertOperation(sql, kind: "refresh", requestRefreshHMAC: incomingRefreshHMAC, operationID: request.operationID, credentials: credentials, issuedAt: issuedAt, replayExpiresAt: deadlines.replayExpiresAt)
            return (.rotated(credentials), nil, (userUUID, deviceUUID, controlVersion))
        }
        if let revokedDeviceID = committed.revokedDeviceID {
            SessionRevocationFloorCache.recordDeviceRevoked(deviceID: revokedDeviceID)
        }
        if let control = committed.control {
            SessionRevocationFloorCache.recordControlVersion(userID: control.0, deviceID: control.1, controlVersion: control.2)
        }
        return committed.outcome
    }

    private func slidSessionDeadline(
        deviceCreatedAt: Date?,
        currentExpiresAt: Date,
        issuedAt: Date
    ) throws -> Date {
        let candidate = max(currentExpiresAt, issuedAt.addingTimeInterval(sessionIdleLifetime))
        let resolved: Date
        if let maximumSessionLifetime {
            let anchor = deviceCreatedAt ?? issuedAt
            resolved = max(currentExpiresAt, min(candidate, anchor.addingTimeInterval(maximumSessionLifetime)))
        } else {
            resolved = candidate
        }
        guard postgresTimestampCanEncode(resolved),
              postgresFutureTimestamp(now: resolved, interval: 600) != nil
        else {
            throw DeviceCredentialServiceError.unavailable
        }
        return resolved
    }

    private func credentialDeadlines(issuedAt: Date, sessionExpiresAt: Date) throws -> DeviceCredentialDeadlines {
        try .init(issuedAt: issuedAt, sessionExpiresAt: sessionExpiresAt,
                  accessLifetime: accessTokenLifetime, refreshLifetime: refreshCredentialLifetime,
                  replayWindow: replayWindow)
    }

    private func makeCredentials(
        userID: UserID,
        deviceID: DeviceID,
        accessToken: String,
        accessExpiresAt: Date,
        refreshCredential: String,
        capability: IssuedDeviceRevocationCapability
    ) throws -> IssuedDeviceCredentials {
        try .init(
            userID: userID,
            deviceID: deviceID,
            accessToken: accessToken,
            accessTokenExpiresAt: accessExpiresAt,
            refreshCredential: refreshCredential,
            revocationCredential: capability.credential,
            revocationCredentialExpiresAt: capability.expiresAt
        )
    }

    private func insertNewRefreshSession(
        _ sql: any SQLDatabase,
        userID: UUID,
        deviceID: UUID,
        refreshCredential: String,
        issuedAt: Date,
        refreshExpiresAt: Date
    ) async throws {
        try await sql.raw("INSERT INTO im.device_refresh_sessions (user_id, device_id, refresh_hmac, issued_at, expires_at) VALUES (\(bind: userID), \(bind: deviceID), \(bind: tokenHMACKey.digest(refreshCredential)), \(bind: issuedAt), \(bind: refreshExpiresAt))").run()
    }

    private func currentDeviceControlVersion(_ sql: any SQLDatabase, userID: UUID, deviceID: UUID) async throws -> Int64 {
        let value = try await sql.raw("""
            SELECT COALESCE(
                (SELECT latest_change_version FROM im.realtime_device_control_versions
                 WHERE user_id = \(bind: userID) AND device_id = \(bind: deviceID)),
                0
            ) AS value
            """).first(decoding: ControlVersionValueRow.self)?.value ?? 0
        guard value >= 0 else { throw DeviceCredentialServiceError.malformedPersistence }
        return value
    }

    private func issueAccessTicket(
        userID: UserID,
        deviceID: DeviceID,
        issuedAt: Date,
        expiresAt: Date,
        credentialControlVersion: Int64
    ) throws -> (ticket: String, alignedExpiresAt: Date) {
        guard credentialControlVersion >= 0,
              let issuedTimestamp = try? PersistenceTimestamp(date: issuedAt),
              let expiresTimestamp = try? PersistenceTimestamp(date: expiresAt),
              expiresTimestamp.microseconds > issuedTimestamp.microseconds
        else {
            throw DeviceCredentialServiceError.unavailable
        }
        let alignedExpiresAt = expiresTimestamp.date
        guard postgresTimestampCanEncode(alignedExpiresAt) else {
            throw DeviceCredentialServiceError.unavailable
        }
        do {
            let ticket = try SessionTicketCodec.issue(
                userID: userID,
                deviceID: deviceID,
                issuedAtMicroseconds: issuedTimestamp.microseconds,
                expiresAtMicroseconds: expiresTimestamp.microseconds,
                credentialControlVersion: credentialControlVersion,
                key: tokenHMACKey
            )
            return (ticket, alignedExpiresAt)
        } catch {
            throw DeviceCredentialServiceError.unavailable
        }
    }

    private func insertOperation(_ sql: any SQLDatabase, kind: String, requestRefreshHMAC: String?, operationID: UUID, credentials: IssuedDeviceCredentials, issuedAt: Date, replayExpiresAt: Date) async throws {
        let context = replayContext(userID: credentials.userID, deviceID: credentials.deviceID, operationID: operationID)
        try await sql.raw("INSERT INTO im.device_credential_operations (device_id, operation_id, operation_kind, user_id, request_refresh_hmac, resulting_access_token_hmac, encrypted_access_token, encrypted_refresh_credential, encrypted_revocation_credential, revocation_credential_expires_at, access_token_expires_at, replay_expires_at, created_at) VALUES (\(bind: persistenceUUID(credentials.deviceID, invalid: DeviceCredentialServiceError.malformedPersistence)), \(bind: operationID), \(bind: kind), \(bind: persistenceUUID(credentials.userID, invalid: DeviceCredentialServiceError.malformedPersistence)), \(bind: requestRefreshHMAC), \(bind: tokenHMACKey.digest(credentials.accessToken)), \(bind: try replayEnvelopeKey.seal(credentials.accessToken, authenticating: context)), \(bind: try replayEnvelopeKey.seal(credentials.refreshCredential, authenticating: context)), \(bind: try replayEnvelopeKey.seal(credentials.revocationCredential.rawValue, authenticating: context)), \(bind: credentials.revocationCredentialExpiresAt), \(bind: credentials.accessTokenExpiresAt), \(bind: replayExpiresAt), \(bind: issuedAt))").run()
    }

    private func credentials(from operation: CredentialOperationRow, request: TrustedDeviceRegistration) throws -> IssuedDeviceCredentials {
        let userID = try UserID(operation.userID.uuidString), deviceID = try DeviceID(operation.deviceID.uuidString)
        let context = replayContext(userID: userID, deviceID: deviceID, operationID: request.operationID)
        return try .init(userID: userID, deviceID: deviceID, accessToken: replayEnvelopeKey.open(operation.encryptedAccessToken, authenticating: context), accessTokenExpiresAt: operation.accessTokenExpiresAt, refreshCredential: replayEnvelopeKey.open(operation.encryptedRefreshCredential, authenticating: context), revocationCredential: .init(rawValue: replayEnvelopeKey.open(operation.encryptedRevocationCredential, authenticating: context)), revocationCredentialExpiresAt: operation.revocationCredentialExpiresAt)
    }

    private func credentials(from operation: CredentialOperationRow, request: DeviceCredentialRefresh) throws -> IssuedDeviceCredentials {
        let userID = try UserID(operation.userID.uuidString), deviceID = try DeviceID(operation.deviceID.uuidString)
        let context = replayContext(userID: userID, deviceID: deviceID, operationID: request.operationID)
        return try .init(userID: userID, deviceID: deviceID, accessToken: replayEnvelopeKey.open(operation.encryptedAccessToken, authenticating: context), accessTokenExpiresAt: operation.accessTokenExpiresAt, refreshCredential: replayEnvelopeKey.open(operation.encryptedRefreshCredential, authenticating: context), revocationCredential: .init(rawValue: replayEnvelopeKey.open(operation.encryptedRevocationCredential, authenticating: context)), revocationCredentialExpiresAt: operation.revocationCredentialExpiresAt)
    }

    private func credentialOperation(_ sql: any SQLDatabase, deviceID: UUID, operationID: UUID) async throws -> CredentialOperationRow? {
        try await sql.raw("SELECT device_id, operation_id, operation_kind, user_id, request_refresh_hmac, encrypted_access_token, encrypted_refresh_credential, encrypted_revocation_credential, revocation_credential_expires_at, access_token_expires_at, replay_expires_at FROM im.device_credential_operations WHERE device_id = \(bind: deviceID) AND operation_id = \(bind: operationID)").first(decoding: CredentialOperationRow.self)
    }

    private func isConsumedRefreshCredential(
        _ sql: any SQLDatabase,
        userID: UUID,
        deviceID: UUID,
        refreshHMAC: String
    ) async throws -> Bool {
        try await sql.raw("SELECT 1 FROM im.device_refresh_token_history WHERE device_id = \(bind: deviceID) AND user_id = \(bind: userID) AND refresh_hmac = \(bind: refreshHMAC) LIMIT 1").first() != nil
    }

    private func revokeDevice(_ sql: any SQLDatabase, userID: UUID, deviceID: UUID, at now: Date) async throws {
        // 每次修改都必须锚定权威的用户与设备记录。设备未知或不匹配时，
        // 须以终态无操作结束：为其插入撤销事件会违反事件外键；
        // 若请求携带错误的用户 ID，仅凭设备 ID 撤销刷新会话
        // 还可能影响其他账号。
        try await sql.raw("""
            WITH revoked_device AS MATERIALIZED (
                UPDATE im.auth_devices
                SET revoked_at = COALESCE(revoked_at, \(bind: now))
                WHERE user_id = \(bind: userID)
                  AND device_id = \(bind: deviceID)
                RETURNING user_id, device_id
            ), revoked_refresh_session AS (
                UPDATE im.device_refresh_sessions AS session
                SET revoked_at = COALESCE(session.revoked_at, \(bind: now))
                FROM revoked_device AS device
                WHERE session.device_id = device.device_id
                RETURNING session.device_id
            )
            INSERT INTO im.device_revocation_events (user_id, device_id, created_at)
            SELECT user_id, device_id, \(bind: now)
            FROM revoked_device
            ON CONFLICT (device_id) DO NOTHING
            """).run()
        SessionRevocationFloorCache.scheduleImmediateRefresh()
    }

    private func lock(_ sql: any SQLDatabase, key: String) async throws {
        try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: key), 0))").run()
    }

    private func lockAccountState(_ sql: any SQLDatabase, userID: UUID) async throws {
        try await lock(sql, key: "account-state:" + userID.uuidString)
    }

    private func isAccountDisabled(_ sql: any SQLDatabase, userID: UUID) async throws -> Bool {
        try await sql.raw("SELECT 1 FROM im.account_disables WHERE user_id = \(bind: userID)").first() != nil
    }

    private func isSpecialAccount(_ sql: any SQLDatabase, userID: UUID) async throws -> Bool {
        try await sql.raw("SELECT 1 FROM im.special_accounts WHERE account_user_id = \(bind: userID) AND status = 'active'").first() != nil
    }

    private func activeDeviceCount(_ sql: any SQLDatabase, userID: UUID, at observedAt: Date) async throws -> Int {
        try await sql.raw("SELECT COUNT(*)::integer AS count FROM im.auth_devices WHERE user_id = \(bind: userID) AND revoked_at IS NULL AND session_expires_at > \(bind: observedAt)")
            .first(decoding: DeviceCountRow.self)?.count ?? 0
    }

    private func newDeviceRegistrationRetryAfter(
        _ sql: any SQLDatabase,
        userID: UUID,
        now: Date
    ) async throws -> Int? {
        try await PostgresDeviceRegistrationBudget(policy: registrationPolicy)
            .retryAfter(sql, userID: userID, now: now)
    }

    private func recordSuccessfulNewDeviceRegistration(
        _ sql: any SQLDatabase,
        userID: UUID,
        now: Date
    ) async throws {
        try await PostgresDeviceRegistrationBudget(policy: registrationPolicy)
            .recordSuccess(sql, userID: userID, now: now)
    }

    private func normalizedMetadata(_ metadata: DeviceRegistrationMetadata) throws -> (displayName: String, platform: String) {
        let validated = try DeviceRegistrationMetadata.validated(
            displayName: metadata.displayName,
            platform: metadata.platform
        )
        return (validated.displayName, validated.platform)
    }

    private func replayContext(userID: UserID, deviceID: DeviceID, operationID: UUID) -> Data {
        Data("credential-replay|\(userID.rawValue)|\(deviceID.rawValue)|\(operationID.uuidString)".utf8)
    }
}

private struct DeviceRow: Decodable {
    let userID: UUID
    let createdAt: Date?
    let revokedAt: Date?
    let sessionExpiresAt: Date
    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case createdAt = "created_at"
        case revokedAt = "revoked_at"
        case sessionExpiresAt = "session_expires_at"
    }
}

private struct DeviceCountRow: Decodable { let count: Int }
private struct ControlVersionValueRow: Decodable { let value: Int64 }

private struct RefreshSessionRow: Decodable {
    let familyGeneration: Int64
    let refreshHMAC: String
    let expiresAt: Date
    let revokedAt: Date?
    enum CodingKeys: String, CodingKey {
        case familyGeneration = "family_generation"
        case refreshHMAC = "refresh_hmac"
        case expiresAt = "expires_at"
        case revokedAt = "revoked_at"
    }
}

private struct CredentialOperationRow: Decodable {
    let deviceID: UUID
    let operationID: UUID
    let operationKind: String
    let userID: UUID
    let requestRefreshHMAC: String?
    let encryptedAccessToken: String
    let encryptedRefreshCredential: String
    let encryptedRevocationCredential: String
    let revocationCredentialExpiresAt: Date
    let accessTokenExpiresAt: Date
    let replayExpiresAt: Date
    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"; case operationID = "operation_id"; case operationKind = "operation_kind"
        case userID = "user_id"; case requestRefreshHMAC = "request_refresh_hmac"
        case encryptedAccessToken = "encrypted_access_token"; case encryptedRefreshCredential = "encrypted_refresh_credential"
        case encryptedRevocationCredential = "encrypted_revocation_credential"; case revocationCredentialExpiresAt = "revocation_credential_expires_at"
        case accessTokenExpiresAt = "access_token_expires_at"; case replayExpiresAt = "replay_expires_at"
    }
}
