import Foundation
import Crypto

/// 当前可见投影的稳定排序键，用于快照的键集分页及跨页重复检查。
///
/// 按投影类型、实体键依次比较 Swift 字符串；数据库分页顺序必须与协议顺序一致。
/// 合成 `Codable` 解码不执行初始化校验；页面编解码器会从线格式字段重新构造键。
public struct SnapshotProjectionKey: Equatable, Hashable, Comparable, Sendable, Codable {
    /// 投影类型字符串，初始化要求非空且不超过 64 个 UTF-8 字节。
    public let projectionKind: String
    /// 类型内实体键，初始化要求非空且不超过 512 个 UTF-8 字节。
    public let entityKey: String

    /// 检查字节长度后保存排序键，不裁剪、规范化或过滤控制字符。
    ///
    /// - Parameters:
    ///   - projectionKind: 投影类型，非空且最多 64 个 UTF-8 字节。
    ///   - entityKey: 实体键，非空且最多 512 个 UTF-8 字节。
    /// - Throws: 长度不合法时抛出 ``SnapshotProjectionV3Error/invalidKey``。
    public init(projectionKind: String, entityKey: String) throws {
        guard !projectionKind.isEmpty, projectionKind.utf8.count <= 64,
              !entityKey.isEmpty, entityKey.utf8.count <= 512
        else { throw SnapshotProjectionV3Error.invalidKey }
        self.projectionKind = projectionKind
        self.entityKey = entityKey
    }

    /// 先比较投影类型，再比较实体键；相同键不小于自身。
    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.projectionKind, lhs.entityKey) < (rhs.projectionKind, rhs.entityKey)
    }

    /// 独立编码排序键时使用的蛇形字段名。
    private enum CodingKeys: String, CodingKey {
        /// 投影类型的线格式字段名。
        case projectionKind = "projection_kind"
        /// 实体键的线格式字段名。
        case entityKey = "entity_key"
    }
}

/// 快照中的一条当前状态投影，保留与增量同步一致的 JSON 载荷词汇。
///
/// 这里只检查序列号及载荷字节边界；不解析 JSON，不核对载荷内容与键、源事件的一致性。
public struct SnapshotProjectionItem: Equatable, Sendable {
    /// 投影稳定排序键。
    public let key: SnapshotProjectionKey
    /// 产生该当前状态的源事件标识。
    public let sourceEventID: EventID
    /// 源投影序列号，范围为 1 至 Int64.max。
    public let sequence: UInt64
    /// 不透明的投影 JSON 字节，页面编码时会转为 Base64。
    public let payload: Data

    /// 创建一条有界投影。
    ///
    /// - Parameters:
    ///   - key: 已构造的投影键；此处不重复校验其字段。
    ///   - sourceEventID: 源事件标识。
    ///   - sequence: 正的有符号 64 位范围内序列号。
    ///   - payload: 非空且不超过 44 KiB 的载荷。
    /// - Throws: 序列号或载荷大小不合法时抛出 ``SnapshotProjectionV3Error/invalidItem``。
    public init(key: SnapshotProjectionKey, sourceEventID: EventID, sequence: UInt64, payload: Data) throws {
        guard sequence > 0, sequence <= UInt64(Int64.max), !payload.isEmpty,
              payload.count <= SnapshotProjectionV3Codec.maximumItemBytes
        else { throw SnapshotProjectionV3Error.invalidItem }
        self.key = key
        self.sourceEventID = sourceEventID
        self.sequence = sequence
        self.payload = payload
    }
}

/// 非空且按键严格递增的快照页面。
///
/// 初始化只保证页内有序与唯一；跨页连续性、全局唯一性和总量限制需由构建器及导入器维护。
public struct SnapshotProjectionV3Page: Equatable, Sendable {
    /// 已按键严格递增排列的投影条目。
    public let items: [SnapshotProjectionItem]

    /// 校验页面条目数与严格排序，不自动排序或去重。
    ///
    /// - Parameter items: 1 至 500 条投影，任意相邻键必须严格递增。
    /// - Throws: 空页、超量、乱序或重复键抛出 ``SnapshotProjectionV3Error/invalidPage``。
    /// - Note: 页面编码后的字节预算由编码器另行检查。
    public init(items: [SnapshotProjectionItem]) throws {
        guard !items.isEmpty, items.count <= SnapshotProjectionV3Codec.maximumPageItems else {
            throw SnapshotProjectionV3Error.invalidPage
        }
        for pair in zip(items, items.dropFirst()) where pair.0.key >= pair.1.key {
            throw SnapshotProjectionV3Error.invalidPage
        }
        self.items = items
    }

    /// 页首排序键；初始化器保证页面非空。
    public var firstKey: SnapshotProjectionKey { items[0].key }
    /// 页尾排序键，可供下一页的键集分页使用。
    public var lastKey: SnapshotProjectionKey { items[items.count - 1].key }
}

/// 快照 V3 的有界确定性二进制页面编解码器。
///
/// 采用定长魔数头部、大端序整数、16 字节二进制事件 UUID 与原始二进制投影载荷，彻底消除页面 JSON 与 Base64 膨胀。
/// 整份快照的页数、条目数及总字节限制在此声明，由上层累计执行。
public enum SnapshotProjectionV3Codec {
    /// 页面二进制线格式版本号 32，与产品名 V3 分开维护。
    public static let schemaVersion: UInt32 = 32
    /// 单页最多 500 项。
    public static let maximumPageItems = 500
    /// 单条原始二进制载荷最多 44 KiB，保证单条最大投影加上头部元数据始终可放入 60 KiB 页面预算。
    public static let maximumItemBytes = 44 * 1_024
    // Leaves headroom for the protobuf envelope inside the protocol's current
    // 64 KiB frame limit.
    /// 单页编码后最多 60 KiB，为协议帧的外层封装保留空间。
    public static let maximumPageBytes = 60 * 1_024
    /// 整份快照最多 4096 页；单页编解码不会累计检查。
    public static let maximumPageCount = 4_096
    /// 整份快照最多一百万项；由构建器和导入器累计检查。
    public static let maximumTotalItems: UInt64 = 1_000_000
    /// 整份快照最多 256 MiB；由构建器和导入器累计检查。
    public static let maximumTotalBytes: UInt64 = 256 * 1_024 * 1_024

    private static let magic: [UInt8] = [0x49, 0x4D, 0x53, 0x33] // "IMS3"

    /// 编码页面并检查最终二进制字节预算。
    ///
    /// - Parameter page: 已构造的有序页面。
    /// - Returns: 确定性二进制页面字节。
    /// - Throws: 事件标识非 UUID 时抛出 `invalidPage`；超过 60 KiB 抛出 ``SnapshotProjectionV3Error/pageTooLarge``。
    public static func encode(_ page: SnapshotProjectionV3Page) throws -> Data {
        var estimated = 10
        for item in page.items {
            estimated += 31 + item.key.projectionKind.utf8.count + item.key.entityKey.utf8.count + item.payload.count
        }
        guard estimated <= maximumPageBytes else { throw SnapshotProjectionV3Error.pageTooLarge }
        var output = Data()
        output.reserveCapacity(estimated)
        output.append(contentsOf: magic)
        appendUInt32(&output, schemaVersion)
        appendUInt16(&output, UInt16(page.items.count))
        for item in page.items {
            let kindBytes = Data(item.key.projectionKind.utf8)
            let entityBytes = Data(item.key.entityKey.utf8)
            guard let eventBytes = item.sourceEventID.wireBytes,
                  let kindLength = UInt8(exactly: kindBytes.count),
                  let entityLength = UInt16(exactly: entityBytes.count),
                  let payloadLength = UInt32(exactly: item.payload.count)
            else {
                throw SnapshotProjectionV3Error.invalidPage
            }
            output.append(kindLength)
            output.append(kindBytes)
            appendUInt16(&output, entityLength)
            output.append(entityBytes)
            output.append(eventBytes)
            appendUInt64(&output, item.sequence)
            appendUInt32(&output, payloadLength)
            output.append(item.payload)
        }
        guard output.count <= maximumPageBytes else { throw SnapshotProjectionV3Error.pageTooLarge }
        return output
    }

    /// 从二进制线格式解码，并通过领域初始化器重新校验键、条目与页面。
    ///
    /// - Parameter payload: 非空且不超过 60 KiB 的页面二进制字节。
    /// - Returns: 已通过页内校验的快照页面。
    /// - Throws: 空输入或超预算抛出 `pageTooLarge`；二进制结构损坏抛出 `invalidPage`；版本不符抛出 `unsupportedSchemaVersion`。
    public static func decode(_ payload: Data) throws -> SnapshotProjectionV3Page {
        guard !payload.isEmpty, payload.count <= maximumPageBytes else {
            throw SnapshotProjectionV3Error.pageTooLarge
        }
        var cursor = payload.startIndex
        let end = payload.endIndex
        guard end - cursor >= 10 else { throw SnapshotProjectionV3Error.invalidPage }
        guard payload[cursor] == magic[0],
              payload[cursor + 1] == magic[1],
              payload[cursor + 2] == magic[2],
              payload[cursor + 3] == magic[3]
        else {
            throw SnapshotProjectionV3Error.invalidPage
        }
        cursor += 4
        let version = readUInt32(payload, at: &cursor)
        guard version == schemaVersion else {
            throw SnapshotProjectionV3Error.unsupportedSchemaVersion
        }
        let itemCount = Int(readUInt16(payload, at: &cursor))
        guard itemCount > 0, itemCount <= maximumPageItems else {
            throw SnapshotProjectionV3Error.invalidPage
        }
        var items: [SnapshotProjectionItem] = []
        items.reserveCapacity(itemCount)
        for _ in 0..<itemCount {
            guard end - cursor >= 1 else { throw SnapshotProjectionV3Error.invalidPage }
            let kindLength = Int(payload[cursor])
            cursor += 1
            guard kindLength > 0, end - cursor >= kindLength else { throw SnapshotProjectionV3Error.invalidPage }
            guard let kind = String(data: payload[cursor..<(cursor + kindLength)], encoding: .utf8) else {
                throw SnapshotProjectionV3Error.invalidPage
            }
            cursor += kindLength

            guard end - cursor >= 2 else { throw SnapshotProjectionV3Error.invalidPage }
            let entityLength = Int(readUInt16(payload, at: &cursor))
            guard entityLength > 0, end - cursor >= entityLength else { throw SnapshotProjectionV3Error.invalidPage }
            guard let entityKey = String(data: payload[cursor..<(cursor + entityLength)], encoding: .utf8) else {
                throw SnapshotProjectionV3Error.invalidPage
            }
            cursor += entityLength

            guard end - cursor >= 16 + 8 + 4 else { throw SnapshotProjectionV3Error.invalidPage }
            let eventID: EventID
            do {
                eventID = try EventID(wireBytes: Data(payload[cursor..<(cursor + 16)]))
            } catch {
                throw SnapshotProjectionV3Error.invalidPage
            }
            cursor += 16

            let sequence = readUInt64(payload, at: &cursor)
            let payloadLength = Int(readUInt32(payload, at: &cursor))
            guard end - cursor >= payloadLength else { throw SnapshotProjectionV3Error.invalidPage }
            let itemPayload = Data(payload[cursor..<(cursor + payloadLength)])
            cursor += payloadLength

            let key = try SnapshotProjectionKey(projectionKind: kind, entityKey: entityKey)
            let item = try SnapshotProjectionItem(key: key, sourceEventID: eventID, sequence: sequence, payload: itemPayload)
            items.append(item)
        }
        guard cursor == end else { throw SnapshotProjectionV3Error.invalidPage }
        return try SnapshotProjectionV3Page(items: items)
    }

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64(_ data: inout Data, _ value: UInt64) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func readUInt16(_ data: Data, at cursor: inout Data.Index) -> UInt16 {
        let b0 = UInt16(data[cursor])
        let b1 = UInt16(data[cursor + 1])
        cursor += 2
        return (b0 << 8) | b1
    }

    private static func readUInt32(_ data: Data, at cursor: inout Data.Index) -> UInt32 {
        var result: UInt32 = 0
        for index in 0..<4 {
            result = (result << 8) | UInt32(data[cursor + index])
        }
        cursor += 4
        return result
    }

    private static func readUInt64(_ data: Data, at cursor: inout Data.Index) -> UInt64 {
        var result: UInt64 = 0
        for index in 0..<8 {
            result = (result << 8) | UInt64(data[cursor + index])
        }
        cursor += 8
        return result
    }
}

/// 快照键、条目、页面和版本的校验错误。
public enum SnapshotProjectionV3Error: Error, Equatable, Sendable {
    /// 键为空或超出字节限制。
    case invalidKey
    /// 条目序列号或载荷长度非法。
    case invalidItem
    /// 页面结构、条目数量、排序或条目转换非法。
    case invalidPage
    /// 编码页面超过字节预算，或待解码输入为空、超过预算。
    case pageTooLarge
    /// 页面声明的线格式版本不受支持。
    case unsupportedSchemaVersion
}

/// 快照构建器、传输层与本地导入器共享的 SHA-256 摘要链规则。
///
/// 摘要以小写十六进制输出；链用于核对内容与顺序，本身不是签名或身份认证。
/// 辅助方法直接散列输入，不校验索引、摘要格式或键的业务合法性。
public enum SnapshotV3Digest {
    /// 计算绑定基线序列、能力配置和当前线格式版本的初始摘要。
    ///
    /// - Parameters:
    ///   - baseSequence: 快照基线序列号，以十进制文本参与摘要。
    ///   - capabilityProfile: 能力配置字符串，原样参与摘要。
    /// - Returns: 对协议域标识、版本、基线与配置以 NUL 分隔后的 UTF-8 字节计算的摘要。
    public static func initial(baseSequence: UInt64, capabilityProfile: String) -> String {
        sha256(Data("IM-SNAPSHOT-V3\u{0}\(SnapshotProjectionV3Codec.schemaVersion)\u{0}\(baseSequence)\u{0}\(capabilityProfile)".utf8))
    }

    /// 把一页的摘要与边界追加到摘要链。
    ///
    /// - Parameters:
    ///   - previous: 上一链节点的摘要文本。
    ///   - pageIndex: 本页索引；连续性由调用者检查。
    ///   - pageDigest: 本页原始编码字节的摘要。
    ///   - firstKey: 页首投影键。
    ///   - lastKey: 页尾投影键。
    ///   - itemCount: 页内条目数量；此处不与页面核对。
    /// - Returns: 按参数定义顺序以 NUL 分隔后计算的 SHA-256 摘要。
    /// - Note: 字符串直接拼接而非长度前缀编码；该方法不检查输入内是否含 NUL，调用方须维持协议输入约束。
    public static func next(
        previous: String,
        pageIndex: UInt32,
        pageDigest: String,
        firstKey: SnapshotProjectionKey,
        lastKey: SnapshotProjectionKey,
        itemCount: UInt32
    ) -> String {
        sha256(Data([
            previous, String(pageIndex), pageDigest,
            firstKey.projectionKind, firstKey.entityKey,
            lastKey.projectionKind, lastKey.entityKey,
            String(itemCount),
        ].joined(separator: "\u{0}").utf8))
    }

    /// 计算页面原始字节的摘要，不解码页面结构。
    ///
    /// - Parameter payload: 实际传输或保存的页面字节。
    /// - Returns: 小写十六进制 SHA-256 摘要。
    public static func page(_ payload: Data) -> String { sha256(payload) }

    /// 将 64 字符小写十六进制 SHA-256 摘要转换为 32 字节线协议二进制。
    public static func hexToWireBytes(_ hex: String) throws -> Data {
        try BinaryDigestWireCodec.decodeHex(hex, expectedByteCount: 32)
    }

    /// 将 32 字节线协议二进制 SHA-256 摘要转换为 64 字符小写十六进制文本。
    public static func wireBytesToHex(_ bytes: Data) throws -> String {
        try BinaryDigestWireCodec.encodeLowercaseHex(bytes, expectedByteCount: 32)
    }

    /// 统一将 SHA-256 的每个字节格式化为两位小写十六进制。
    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
