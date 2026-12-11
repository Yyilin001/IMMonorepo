import Foundation

/// 基础领域输入不符合标识、数值或代次约束时的错误。
public enum CoreError: Error, Equatable, Sendable {
    case invalidIdentifier
    case invalidNonNegativeValue
    case invalidPositiveValue
    case invalidGeneration
}

/// 标识用途的类型标签，使房间、用户、设备和操作 ID 在编译期不可混用。
public protocol IdentifierTag: Sendable {}

/// 不透明且可安全放入 URL 路径的领域标识。
///
/// Tag 区分身份用途；输入仅允许 RFC 3986 unreserved ASCII，最多 128 UTF-8 字节。
/// UUID 形式统一为 Foundation 规范表示，其他标识保留原拼写。
/// 标识有效不等于调用者有权限使用它，授权由业务边界负责。
public struct Identifier<Tag: IdentifierTag>: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    private enum Storage: Sendable {
        case uuid(UUID)
        case opaque(String)
    }

    private let storage: Storage

    /// 验证并规范化后的标识文本；也是编码与文本展示使用的身份。
    public var rawValue: String {
        switch storage {
        case .uuid(let uuid):
            IdentifierUUID.format(uuid)
        case .opaque(let text):
            text
        }
    }

    /// 输入为 UUID 时返回其强类型表示；其他不透明标识为 nil。
    ///
    /// 持久化适配器可直接使用此值绑定 UUID 列，避免重复解析或临时字符串分配。
    public var uuidValue: UUID? {
        switch storage {
        case .uuid(let uuid):
            uuid
        case .opaque:
            nil
        }
    }

    /// 原始标识允许的最大 UTF-8 字节数。
    public static var maximumUTF8Bytes: Int { 128 }

    /// 验证外部标识，并规范化 UUID 的大小写形式。
    ///
    /// - Parameter rawValue: 非空、至多 128 字节的 URL 路径安全文本。
    /// - Throws: 格式或长度不合规时抛出 ``CoreError/invalidIdentifier``。
    public init(_ rawValue: String) throws {
        if let uuid = IdentifierUUID.parse(rawValue) {
            self.storage = .uuid(uuid)
            return
        }
        guard !rawValue.isEmpty,
              rawValue.utf8.count <= Self.maximumUTF8Bytes,
              rawValue.utf8.allSatisfy(Self.isUnreservedASCII)
        else {
            throw CoreError.invalidIdentifier
        }
        // UUID-backed IDs are emitted by PostgreSQL, HTTP, and protobuf
        // boundaries. Those boundaries are allowed to differ only in UUID
        // letter casing, never in identity. Store them directly as 16-byte
        // UUID values so dictionary lookups, equality, and hashing avoid heap
        // allocations while preserving canonical uppercase spelling on demand.
        if let uuid = UUID(uuidString: rawValue) {
            self.storage = .uuid(uuid)
        } else {
            self.storage = .opaque(rawValue)
        }
    }

    /// 由已解析的 UUID 构造标识，无需再次扫描字符、解析文本或分配堆字符串。
    ///
    /// - Parameter uuid: 由可信类型边界提供的 UUID。
    public init(uuid: UUID) {
        self.storage = .uuid(uuid)
    }

    /// 由线协议 16 字节大端 RFC 4122 二进制 UUID 构造标识。
    ///
    /// - Parameter wireBytes: 恰好 16 字节的原始 UUID。
    /// - Throws: 字节长度不为 16 时抛出 ``CoreError/invalidIdentifier``。
    public init(wireBytes: Data) throws {
        self.init(uuid: try UUID(wireBytes: wireBytes))
    }

    /// 标识底层为 UUID 时返回其 16 字节线协议表示；非 UUID 不透明标识返回 nil。
    public var wireBytes: Data? {
        uuidValue?.wireBytes
    }

    /// 提取线协议必需的 16 字节二进制 UUID。
    ///
    /// - Throws: 底层标识不是 UUID 时抛出 ``CoreError/invalidIdentifier``。
    public func requireWireBytes() throws -> Data {
        guard let uuidValue else { throw CoreError.invalidIdentifier }
        return uuidValue.wireBytes
    }

    /// 标识的规范文本表示；不包含额外类型标签。
    public var description: String { rawValue }

    /// 按与直接构造相同的规则解码标识，避免 Codable 绕过验证。
    ///
    /// - Parameter decoder: 提供含 `rawValue` 字段的编码容器。
    /// - Throws: 字段解码错误，或 ``CoreError/invalidIdentifier``。
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(container.decode(String.self, forKey: .rawValue))
    }

    /// 将规范标识编码到 `rawValue` 字段；UUID 缓存不写入线格式。
    ///
    /// - Parameter encoder: 目标编码器。
    /// - Throws: 编码器拒绝字段或容器时返回其错误。
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rawValue, forKey: .rawValue)
    }

    /// 按规范文本的字典序排序，不表示事件发生顺序或业务优先级。
    public static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case (.uuid(let a), .uuid(let b)):
            return compareUUIDBytes(a, b)
        default:
            return lhs.rawValue < rhs.rawValue
        }
    }

    /// 比较标识身份；UUID 标识直接按 16 字节值比较，零堆分配。
    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case (.uuid(let a), .uuid(let b)):
            return a == b
        case (.opaque(let a), .opaque(let b)):
            return a == b
        default:
            return false
        }
    }

    /// 将与规范身份一致的表示加入哈希；UUID 标识直接哈希 16 字节值。
    public func hash(into hasher: inout Hasher) {
        switch storage {
        case .uuid(let uuid):
            hasher.combine(uuid)
        case .opaque(let text):
            hasher.combine(text)
        }
    }

    private static func compareUUIDBytes(_ lhs: UUID, _ rhs: UUID) -> Bool {
        let a = lhs.uuid
        let b = rhs.uuid
        if a.0 != b.0 { return a.0 < b.0 }
        if a.1 != b.1 { return a.1 < b.1 }
        if a.2 != b.2 { return a.2 < b.2 }
        if a.3 != b.3 { return a.3 < b.3 }
        if a.4 != b.4 { return a.4 < b.4 }
        if a.5 != b.5 { return a.5 < b.5 }
        if a.6 != b.6 { return a.6 < b.6 }
        if a.7 != b.7 { return a.7 < b.7 }
        if a.8 != b.8 { return a.8 < b.8 }
        if a.9 != b.9 { return a.9 < b.9 }
        if a.10 != b.10 { return a.10 < b.10 }
        if a.11 != b.11 { return a.11 < b.11 }
        if a.12 != b.12 { return a.12 < b.12 }
        if a.13 != b.13 { return a.13 < b.13 }
        if a.14 != b.14 { return a.14 < b.14 }
        return a.15 < b.15
    }

    private static func isUnreservedASCII(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41 ... 0x5A, 0x61 ... 0x7A, 0x30 ... 0x39, 0x2D, 0x2E, 0x5F, 0x7E:
            true
        default:
            false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case rawValue
    }
}

/// Canonical UUIDs dominate protobuf and database boundaries. Decode their
/// fixed ASCII layout without Foundation's locale-aware scanf/snprintf path.
/// Other spellings still pass through the existing validation and fallback.
private enum IdentifierUUID {
    static func parse(_ text: String) -> UUID? {
        guard text.utf8.count == 36 else { return nil }
        var source = text
        return source.withUTF8 { bytes in
            var tuple: uuid_t = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
            let valid = withUnsafeMutableBytes(of: &tuple) { output -> Bool in
                var input = 0
                for index in 0..<16 {
                    if input == 8 || input == 13 || input == 18 || input == 23 {
                        guard bytes[input] == 45 else { return false }
                        input += 1
                    }
                    let high = bytes[input], low = bytes[input + 1]
                    guard let a = hex(high), let b = hex(low) else { return false }
                    output[index] = a << 4 | b
                    input += 2
                }
                return true
            }
            guard valid else { return nil }
            return UUID(uuid: tuple)
        }
    }

    static func format(_ uuid: UUID) -> String {
        var tuple = uuid.uuid
        return withUnsafeBytes(of: &tuple) { bytes in
            String(unsafeUninitializedCapacity: 36) { output in
                var position = 0
                for index in 0..<16 {
                    if index == 4 || index == 6 || index == 8 || index == 10 {
                        output[position] = 45; position += 1
                    }
                    let byte = bytes[index], high = byte >> 4, low = byte & 15
                    output[position] = high < 10 ? high + 48 : high + 55
                    output[position + 1] = low < 10 ? low + 48 : low + 55
                    position += 2
                }
                return 36
            }
        }
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }
}

public extension UUID {
    /// 16 字节大端 RFC 4122 二进制线协议表示。
    var wireBytes: Data {
        var tuple = uuid
        return withUnsafeBytes(of: &tuple) { Data($0) }
    }

    /// 由恰好 16 字节的大端 RFC 4122 二进制数据还原 UUID。
    init(wireBytes: Data) throws {
        guard wireBytes.count == 16 else { throw CoreError.invalidIdentifier }
        var tuple: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        _ = withUnsafeMutableBytes(of: &tuple) { destination in
            wireBytes.copyBytes(to: destination)
        }
        self.init(uuid: tuple)
    }
}

/// 定长十六进制摘要（如 32 字节 SHA-256）与小写十六进制文本之间的零歧义转换。
public enum BinaryDigestWireCodec {
    public static func decodeHex(_ hex: String, expectedByteCount: Int = 32) throws -> Data {
        guard hex.utf8.count == expectedByteCount * 2 else { throw CoreError.invalidIdentifier }
        var source = hex
        return try source.withUTF8 { bytes in
            var output = Data(count: expectedByteCount)
            for index in 0..<expectedByteCount {
                guard let high = hexNibble(bytes[index * 2]),
                      let low = hexNibble(bytes[index * 2 + 1])
                else {
                    throw CoreError.invalidIdentifier
                }
                output[index] = (high << 4) | low
            }
            return output
        }
    }

    public static func encodeLowercaseHex(_ data: Data, expectedByteCount: Int = 32) throws -> String {
        guard data.count == expectedByteCount else { throw CoreError.invalidIdentifier }
        return String(unsafeUninitializedCapacity: expectedByteCount * 2) { output in
            var offset = 0
            for byte in data {
                let high = byte >> 4
                let low = byte & 0x0F
                output[offset] = high < 10 ? high + 48 : high + 87
                output[offset + 1] = low < 10 ? low + 48 : low + 87
                offset += 2
            }
            return expectedByteCount * 2
        }
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 97...102: byte - 87
        default: nil
        }
    }
}

public enum RoomIDTag: IdentifierTag {}
public enum UserIDTag: IdentifierTag {}
public enum DeviceIDTag: IdentifierTag {}
public enum MessageIDTag: IdentifierTag {}
public enum EventIDTag: IdentifierTag {}
public enum ClientMessageIDTag: IdentifierTag {}
public enum ShardAdmissionLeaseIDTag: IdentifierTag {}
public enum SnapshotIDTag: IdentifierTag {}
public enum MembershipOperationIDTag: IdentifierTag {}
public enum MessageWithdrawalOperationIDTag: IdentifierTag {}
public enum ModerationOperationIDTag: IdentifierTag {}
public enum MessageEditOperationIDTag: IdentifierTag {}
public enum ReadReceiptOperationIDTag: IdentifierTag {}
public enum DirectRoomOperationIDTag: IdentifierTag {}
public enum GroupRoomOperationIDTag: IdentifierTag {}
public enum StrangerMessagePreferenceOperationIDTag: IdentifierTag {}
public enum UserAddPreferenceOperationIDTag: IdentifierTag {}
public enum ReadReceiptPreferenceOperationIDTag: IdentifierTag {}
public enum LiveActivityPreferenceOperationIDTag: IdentifierTag {}
public enum RelationshipOperationIDTag: IdentifierTag {}
public enum UserBlockOperationIDTag: IdentifierTag {}
public enum ConversationPreferenceOperationIDTag: IdentifierTag {}
public enum PinnedMessageOperationIDTag: IdentifierTag {}
public enum GroupAnnouncementOperationIDTag: IdentifierTag {}
public enum GroupPermissionOperationIDTag: IdentifierTag {}
public enum GroupRoleOperationIDTag: IdentifierTag {}
public enum GroupOwnershipOperationIDTag: IdentifierTag {}
public enum GroupDissolutionOperationIDTag: IdentifierTag {}
public enum MessageForwardOperationIDTag: IdentifierTag {}
public enum MediaIDTag: IdentifierTag {}
public enum MediaUploadOperationIDTag: IdentifierTag {}
public enum ProfileUpdateOperationIDTag: IdentifierTag {}
public enum ContactAliasOperationIDTag: IdentifierTag {}
public enum GroupNicknameOperationIDTag: IdentifierTag {}
public enum MediaUploadSessionIDTag: IdentifierTag {}
public enum GroupInviteIDTag: IdentifierTag {}
public enum GroupInviteOperationIDTag: IdentifierTag {}
public enum GroupJoinRequestIDTag: IdentifierTag {}
public enum GroupJoinRequestOperationIDTag: IdentifierTag {}
public enum GroupJoinDecisionOperationIDTag: IdentifierTag {}

public typealias RoomID = Identifier<RoomIDTag>
public typealias UserID = Identifier<UserIDTag>
public typealias DeviceID = Identifier<DeviceIDTag>
public typealias MessageID = Identifier<MessageIDTag>
public typealias EventID = Identifier<EventIDTag>
public typealias ClientMessageID = Identifier<ClientMessageIDTag>
public typealias ShardAdmissionLeaseID = Identifier<ShardAdmissionLeaseIDTag>
public typealias SnapshotID = Identifier<SnapshotIDTag>
public typealias MembershipOperationID = Identifier<MembershipOperationIDTag>
public typealias MessageWithdrawalOperationID = Identifier<MessageWithdrawalOperationIDTag>
public typealias ModerationOperationID = Identifier<ModerationOperationIDTag>
public typealias MessageEditOperationID = Identifier<MessageEditOperationIDTag>
public typealias ReadReceiptOperationID = Identifier<ReadReceiptOperationIDTag>
public typealias DirectRoomOperationID = Identifier<DirectRoomOperationIDTag>
public typealias GroupRoomOperationID = Identifier<GroupRoomOperationIDTag>
public typealias StrangerMessagePreferenceOperationID = Identifier<StrangerMessagePreferenceOperationIDTag>
public typealias UserAddPreferenceOperationID = Identifier<UserAddPreferenceOperationIDTag>
public typealias ReadReceiptPreferenceOperationID = Identifier<ReadReceiptPreferenceOperationIDTag>
public typealias LiveActivityPreferenceOperationID = Identifier<LiveActivityPreferenceOperationIDTag>
public typealias RelationshipOperationID = Identifier<RelationshipOperationIDTag>
public typealias UserBlockOperationID = Identifier<UserBlockOperationIDTag>
public typealias ConversationPreferenceOperationID = Identifier<ConversationPreferenceOperationIDTag>
public typealias PinnedMessageOperationID = Identifier<PinnedMessageOperationIDTag>
public typealias GroupAnnouncementOperationID = Identifier<GroupAnnouncementOperationIDTag>
public typealias GroupPermissionOperationID = Identifier<GroupPermissionOperationIDTag>
public typealias GroupRoleOperationID = Identifier<GroupRoleOperationIDTag>
public typealias GroupOwnershipOperationID = Identifier<GroupOwnershipOperationIDTag>
public typealias GroupDissolutionOperationID = Identifier<GroupDissolutionOperationIDTag>
public typealias MessageForwardOperationID = Identifier<MessageForwardOperationIDTag>
public typealias MediaID = Identifier<MediaIDTag>
public typealias MediaUploadOperationID = Identifier<MediaUploadOperationIDTag>
public typealias ProfileUpdateOperationID = Identifier<ProfileUpdateOperationIDTag>
public typealias ContactAliasOperationID = Identifier<ContactAliasOperationIDTag>
public typealias GroupNicknameOperationID = Identifier<GroupNicknameOperationIDTag>
public typealias MediaUploadSessionID = Identifier<MediaUploadSessionIDTag>
public typealias GroupInviteID = Identifier<GroupInviteIDTag>
public typealias GroupInviteOperationID = Identifier<GroupInviteOperationIDTag>
public typealias GroupJoinRequestID = Identifier<GroupJoinRequestIDTag>
public typealias GroupJoinRequestOperationID = Identifier<GroupJoinRequestOperationIDTag>
public typealias GroupJoinDecisionOperationID = Identifier<GroupJoinDecisionOperationIDTag>
