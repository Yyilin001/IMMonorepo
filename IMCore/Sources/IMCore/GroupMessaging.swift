import Foundation

/// 创建时确定的群容量等级；各等级的公共消息均使用房间日志。
public enum GroupCapacityClass: String, CaseIterable, Codable, Equatable, Sendable {
    /// 标准群容量等级，最多 500 名成员（写扩散个人通知头 + 离线推送）。
    case standard = "standard"
    /// 超大群容量等级，501 到 100,000 名成员（纯读扩散 + 在线直推 + @提及离线推送）。
    case large = "large"
}

/// 群容量等级的创建规模策略，与工作线程或数据库连接池等瞬时容量配置分开。
public struct GroupCapacityPolicy: Equatable, Sendable {
    /// 标准群最大成员总数：500。超过 500 人的群全部进入纯读扩散模式（`.large`）。
    public static let standardMaximumMembers = 500
    /// 大群最大成员总数：100000。
    public static let largeMaximumMembers = 100_000

    /// 创建无状态的群规模策略。
    public init() {}

    /// 返回指定容量等级的成员总数上限，不读取当前群状态。
    public func maximumMembers(for mode: GroupCapacityClass) -> Int {
        switch mode {
        case .standard: Self.standardMaximumMembers
        case .large: Self.largeMaximumMembers
        }
    }

    /// 判断正成员总数是否不超过指定模式上限；适用于已确定模式的容量检查，不要求该模式与创建推导一致。
    public func accepts(memberCount: Int, mode: GroupCapacityClass) -> Bool {
        memberCount > 0 && memberCount <= maximumMembers(for: mode)
    }

    /// 根据初始成员总数确定模式：1 到 500 为标准群，501 到 100000 为超大群（纯读扩散），其余返回 nil。
    public func capacityClass(forInitialMemberCount memberCount: Int) -> GroupCapacityClass? {
        guard memberCount > 0, memberCount <= Self.largeMaximumMembers else { return nil }
        return memberCount <= Self.standardMaximumMembers ? .standard : .large
    }

    /// 要求指定模式与初始成员总数推导结果完全一致，防止客户端自行选择不符合创建规模的模式。
    public func acceptsInitialMemberCount(_ memberCount: Int, mode: GroupCapacityClass) -> Bool {
        capacityClass(forInitialMemberCount: memberCount) == mode
    }

    /// 根据当前容量等级与变更后成员总数推导结果容量等级。
    /// 标准群在成员总数超过 500 且不超过 100,000 时单向自动升级为超大群（`.large`）；
    /// 已是超大群时不会降级；超过 100,000 或非正时返回 `nil`。
    public func resolvedCapacityClass(current: GroupCapacityClass, nextMemberCount: Int) -> GroupCapacityClass? {
        guard nextMemberCount > 0, nextMemberCount <= Self.largeMaximumMembers else { return nil }
        switch current {
        case .standard:
            return nextMemberCount > Self.standardMaximumMembers ? .large : .standard
        case .large:
            return .large
        }
    }
}

/// 群创建或查询结果，分别携带权威成员总数与本次返回的成员标识列表。
public struct GroupRoom: Equatable, Sendable {
    /// 群房间身份。
    public let roomID: RoomID
    /// 群主用户身份。
    public let ownerUserID: UserID
    /// 返回的群标题，此构造器不重复校验标题约束。
    public let title: String
    /// 群创建时确定的容量等级。
    public let capacityClass: GroupCapacityClass
    /// 权威成员总数，可大于本次返回的标识数量，避免大群响应为报告总数而展开所有成员。
    public let memberCount: Int
    /// 本次返回的成员标识，构造时排序但不去重，不保证是完整成员集。
    public let memberUserIDs: [UserID]
    /// 群创建时间，构造器不校验日期。
    public let createdAt: Date

    /// 保存群结果并校验权威成员总数，排序本次返回的成员列表。
    ///
    /// - Parameters:
    ///   - roomID: 群房间身份。
    ///   - ownerUserID: 群主身份。
    ///   - title: 群标题。
    ///   - capacityClass: 群容量等级。
    ///   - memberUserIDs: 本次响应包含的成员标识，可为空或不完整。
    ///   - memberCount: 可选权威总数，省略时取列表长度。
    ///   - createdAt: 群创建时间。
    /// - Throws: 总数非正、小于列表长度或不能表示为 UInt32 时抛出 invalidMemberCount。
    ///
    /// 不校验成员唯一性、群主是否在列表中、模式容量上限或日期；这些应由权威业务路径保证。
    public init(roomID: RoomID, ownerUserID: UserID, title: String, capacityClass: GroupCapacityClass, memberUserIDs: [UserID], memberCount: Int? = nil, createdAt: Date) throws {
        let resolvedMemberCount = memberCount ?? memberUserIDs.count
        guard resolvedMemberCount >= memberUserIDs.count, resolvedMemberCount > 0,
              UInt32(exactly: resolvedMemberCount) != nil
        else { throw GroupMessagingValidationError.invalidMemberCount }
        self.roomID = roomID
        self.ownerUserID = ownerUserID
        self.title = title
        self.capacityClass = capacityClass
        self.memberCount = resolvedMemberCount
        self.memberUserIDs = memberUserIDs.sorted()
        self.createdAt = createdAt
    }
}

/// 群标题、初始成员或成员总数校验错误。
public enum GroupMessagingValidationError: Error, Equatable, Sendable {
    /// 裁剪后的标题为空、超出字节上限或含控制字符。
    case invalidTitle
    /// 初始成员包含创建者或重复用户。
    case invalidInitialMembers
    /// 总人数非正、小于返回列表长度或不能表示为 UInt32。
    case invalidMemberCount
}
