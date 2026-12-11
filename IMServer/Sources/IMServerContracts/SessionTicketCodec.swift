import Foundation
import IMCore

/// 无状态签名会话票据编解码错误。
public enum SessionTicketError: Error, Equatable, Sendable {
    /// 签发参数不满足格式或时间边界约束。
    case invalidClaims
    /// 票据前缀、Base64URL 编码、版本或标志位非法。
    case malformedTicket
    /// HMAC-SHA256 认证码不匹配。
    case invalidSignature
}

/// 无状态签名会话票据声明。
///
/// 时间戳统一以相对 PostgreSQL 纪元（2000-01-01 00:00:00 UTC）的有符号微秒偏移存储，
/// 保持与数据库 `timestamptz` 完全一致的表示域与微秒精度。
public struct SessionTicketClaims: Equatable, Sendable {
    private static let postgresEpoch = Date(timeIntervalSince1970: 946_684_800)

    public let userID: UserID
    public let deviceID: DeviceID
    public let issuedAtMicroseconds: Int64
    public let expiresAtMicroseconds: Int64
    public let credentialControlVersion: Int64

    public init(
        userID: UserID,
        deviceID: DeviceID,
        issuedAtMicroseconds: Int64,
        expiresAtMicroseconds: Int64,
        credentialControlVersion: Int64
    ) throws {
        guard userID.uuidValue != nil,
              deviceID.uuidValue != nil,
              postgresTimestampMicrosecondsCanEncode(issuedAtMicroseconds),
              postgresTimestampMicrosecondsCanEncode(expiresAtMicroseconds),
              expiresAtMicroseconds > issuedAtMicroseconds,
              credentialControlVersion >= 0
        else {
            throw SessionTicketError.invalidClaims
        }
        self.userID = userID
        self.deviceID = deviceID
        self.issuedAtMicroseconds = issuedAtMicroseconds
        self.expiresAtMicroseconds = expiresAtMicroseconds
        self.credentialControlVersion = credentialControlVersion
    }

    /// 签发时刻对应的 `Date` 表示。
    public var issuedAt: Date {
        Date(timeInterval: Double(issuedAtMicroseconds) / 1_000_000, since: Self.postgresEpoch)
    }

    /// 过期时刻对应的 `Date` 表示。
    public var expiresAt: Date {
        Date(timeInterval: Double(expiresAtMicroseconds) / 1_000_000, since: Self.postgresEpoch)
    }

    /// 将 `Date` 转换为相对 PostgreSQL 纪元（2000-01-01 UTC）的有符号微秒偏移。
    public static func microseconds(for date: Date) throws -> Int64 {
        let raw = (date.timeIntervalSince(postgresEpoch) * 1_000_000).rounded(.towardZero)
        guard let offset = Int64(exactly: raw),
              postgresTimestampMicrosecondsCanEncode(offset)
        else {
            throw SessionTicketError.invalidClaims
        }
        return offset
    }

    /// 将相对 PostgreSQL 纪元的有符号微秒偏移转换为 `Date`。
    public static func date(fromMicroseconds microseconds: Int64) -> Date {
        Date(timeInterval: Double(microseconds) / 1_000_000, since: postgresEpoch)
    }
}

/// `"imst1."` 无状态 HMAC-SHA256 会话票据编解码器。
///
/// 二进制线格式（共 90 字节，Base64URL 无填充编码为精确 120 字符）：
/// - Byte 0: `version = 1` (`UInt8`)
/// - Byte 1: `flags = 0` (`UInt8`)
/// - Bytes 2..<18: `userUUID` (16 字节 RFC 4122 顺序)
/// - Bytes 18..<34: `deviceUUID` (16 字节 RFC 4122 顺序)
/// - Bytes 34..<42: `issuedAtMicroseconds` (`Int64` 大端，相对 2000-01-01 UTC)
/// - Bytes 42..<50: `expiresAtMicroseconds` (`Int64` 大端，相对 2000-01-01 UTC)
/// - Bytes 50..<58: `credentialControlVersion` (`Int64` 大端，`>= 0`)
/// - Bytes 58..<90: 32 字节 `HMAC<SHA256>("im-session-ticket-v1\0" + bytes[0..<58])`
public enum SessionTicketCodec {
    public static let wirePrefix = "imst1."
    public static let encodedPayloadLength = 120
    public static let rawByteCount = 90
    private static let bodyByteCount = 58
    private static let currentVersion: UInt8 = 1
    private static let supportedFlags: UInt8 = 0
    private static let domainSeparator = Data("im-session-ticket-v1\0".utf8)

    /// 以 `Date` 时间戳签发无状态会话票据。
    public static func issue(
        userID: UserID,
        deviceID: DeviceID,
        issuedAt: Date,
        expiresAt: Date,
        credentialControlVersion: Int64,
        key: AccessTokenHMACKey
    ) throws -> String {
        let issuedMicroseconds = try SessionTicketClaims.microseconds(for: issuedAt)
        let expiresMicroseconds = try SessionTicketClaims.microseconds(for: expiresAt)
        return try issue(
            userID: userID,
            deviceID: deviceID,
            issuedAtMicroseconds: issuedMicroseconds,
            expiresAtMicroseconds: expiresMicroseconds,
            credentialControlVersion: credentialControlVersion,
            key: key
        )
    }

    /// 以精确 PostgreSQL 微秒偏移签发无状态会话票据。
    public static func issue(
        userID: UserID,
        deviceID: DeviceID,
        issuedAtMicroseconds: Int64,
        expiresAtMicroseconds: Int64,
        credentialControlVersion: Int64,
        key: AccessTokenHMACKey
    ) throws -> String {
        let claims = try SessionTicketClaims(
            userID: userID,
            deviceID: deviceID,
            issuedAtMicroseconds: issuedAtMicroseconds,
            expiresAtMicroseconds: expiresAtMicroseconds,
            credentialControlVersion: credentialControlVersion
        )
        return try issue(claims: claims, key: key)
    }

    /// 以已验证声明签发无状态会话票据。
    public static func issue(
        claims: SessionTicketClaims,
        key: AccessTokenHMACKey
    ) throws -> String {
        guard let userUUID = claims.userID.uuidValue,
              let deviceUUID = claims.deviceID.uuidValue
        else {
            throw SessionTicketError.invalidClaims
        }

        var body = Data(capacity: bodyByteCount)
        body.append(currentVersion)
        body.append(supportedFlags)
        appendUUID(userUUID, to: &body)
        appendUUID(deviceUUID, to: &body)
        appendBigEndianInt64(claims.issuedAtMicroseconds, to: &body)
        appendBigEndianInt64(claims.expiresAtMicroseconds, to: &body)
        appendBigEndianInt64(claims.credentialControlVersion, to: &body)
        precondition(body.count == bodyByteCount)

        var macInput = Data(capacity: domainSeparator.count + bodyByteCount)
        macInput.append(domainSeparator)
        macInput.append(body)
        let mac = key.authenticationCode(for: macInput)

        var raw = Data(capacity: rawByteCount)
        raw.append(body)
        raw.append(mac)
        precondition(raw.count == rawByteCount)

        return wirePrefix + encodeBase64URLNoPadding(raw)
    }

    /// 以恒定时间 MAC 比较校验并解码无状态会话票据。
    public static func verify(
        _ ticket: String,
        key: AccessTokenHMACKey
    ) throws -> SessionTicketClaims {
        try verify(ticket, keys: [key])
    }

    /// 按顺序使用主签发密钥与可选旧验证密钥（零停机轮换）执行恒定时间 MAC 校验并解码无状态会话票据。
    public static func verify(
        _ ticket: String,
        keys: [AccessTokenHMACKey]
    ) throws -> SessionTicketClaims {
        guard ticket.hasPrefix(wirePrefix) else {
            throw SessionTicketError.malformedTicket
        }
        let encoded = ticket.dropFirst(wirePrefix.count)
        guard encoded.utf8.count == encodedPayloadLength,
              let raw = decodeCanonicalBase64URL90Bytes(encoded),
              raw.count == rawByteCount
        else {
            throw SessionTicketError.malformedTicket
        }

        let body = raw.subdata(in: 0..<bodyByteCount)
        let mac = raw.subdata(in: bodyByteCount..<rawByteCount)
        var macInput = Data(capacity: domainSeparator.count + bodyByteCount)
        macInput.append(domainSeparator)
        macInput.append(body)
        guard keys.contains(where: { $0.isValidAuthenticationCode(mac, authenticating: macInput) }) else {
            throw SessionTicketError.invalidSignature
        }

        guard body[0] == currentVersion, body[1] == supportedFlags else {
            throw SessionTicketError.malformedTicket
        }

        let userUUID = readUUID(from: body, offset: 2)
        let deviceUUID = readUUID(from: body, offset: 18)
        let issuedAtMicroseconds = readBigEndianInt64(from: body, offset: 34)
        let expiresAtMicroseconds = readBigEndianInt64(from: body, offset: 42)
        let credentialControlVersion = readBigEndianInt64(from: body, offset: 50)

        do {
            return try SessionTicketClaims(
                userID: UserID(uuid: userUUID),
                deviceID: DeviceID(uuid: deviceUUID),
                issuedAtMicroseconds: issuedAtMicroseconds,
                expiresAtMicroseconds: expiresAtMicroseconds,
                credentialControlVersion: credentialControlVersion
            )
        } catch {
            throw SessionTicketError.malformedTicket
        }
    }

    private static func appendUUID(_ value: UUID, to data: inout Data) {
        withUnsafeBytes(of: value.uuid) { bytes in
            data.append(contentsOf: bytes)
        }
    }

    private static func readUUID(from data: Data, offset: Int) -> UUID {
        var raw: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &raw) { destination in
            for i in 0..<16 {
                destination[i] = data[offset + i]
            }
        }
        return UUID(uuid: raw)
    }

    private static func appendBigEndianInt64(_ value: Int64, to data: inout Data) {
        let bigEndian = UInt64(bitPattern: value).bigEndian
        withUnsafeBytes(of: bigEndian) { bytes in
            data.append(contentsOf: bytes)
        }
    }

    private static func readBigEndianInt64(from data: Data, offset: Int) -> Int64 {
        var raw: UInt64 = 0
        for i in 0..<8 {
            raw = (raw << 8) | UInt64(data[offset + i])
        }
        return Int64(bitPattern: raw)
    }

    private static func encodeBase64URLNoPadding(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decodeCanonicalBase64URL90Bytes(_ encoded: Substring) -> Data? {
        var standardBytes = [UInt8]()
        standardBytes.reserveCapacity(encodedPayloadLength)
        for byte in encoded.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39: // A-Z, a-z, 0-9
                standardBytes.append(byte)
            case 0x2D: // '-' -> '+'
                standardBytes.append(0x2B)
            case 0x5F: // '_' -> '/'
                standardBytes.append(0x2F)
            default:
                return nil
            }
        }
        guard standardBytes.count == encodedPayloadLength else { return nil }
        let standardString = String(decoding: standardBytes, as: UTF8.self)
        guard let decoded = Data(base64Encoded: standardString),
              decoded.count == rawByteCount
        else {
            return nil
        }
        return decoded
    }
}
