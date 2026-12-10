import IMServerContracts
import Foundation
import IMCore
import SQLKit

/// 解析群聊某个角色的生效权限策略，不把「历史群无策略行」与「显式清空策略」混为一谈。
///
/// 策略标记行不会随操作回执清理而删除，因此可据此区分两种状态：
/// 返回 `nil` 表示角色为群主或没有显式策略，调用方应使用内建默认权限；
/// 返回空集合表示存在显式策略且该策略拒绝全部权限。
///
/// - Parameters:
///   - roomID: 目标房间。
///   - role: 待解析的角色；群主直接返回 `nil`。
///   - sql: 当前事务使用的数据库连接。
/// - Returns: 显式配置的权限集合；无显式策略时为 `nil`。
/// - Throws: 权限行包含未知权限值时抛出
///   ``RoomWriteStoreError/corruptPersistenceState``。
func resolvedGroupPermissions(
    roomID: UUID,
    role: RoomMembershipRole,
    sql: any SQLDatabase
) async throws -> Set<GroupPermission>? {
    guard role != .owner else { return nil }

    let rows = try await sql.raw("""
        SELECT permission, TRUE AS has_policy
        FROM im.group_role_permissions
        WHERE room_id = \(bind: roomID) AND role = \(bind: role.rawValue)
        UNION ALL
        SELECT NULL::text AS permission,
               EXISTS (
                   SELECT 1 FROM im.group_role_policies
                   WHERE room_id = \(bind: roomID) AND role = \(bind: role.rawValue)
               ) AS has_policy
        """).all(decoding: StoredGroupPermissionResolutionRow.self)

    var permissions = Set<GroupPermission>()
    var hasExplicitPolicy = false
    for row in rows {
        if row.hasPolicy { hasExplicitPolicy = true }
        if let raw = row.permission {
            guard let parsed = GroupPermission(rawValue: raw) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            permissions.insert(parsed)
        }
    }
    if !permissions.isEmpty { return permissions }
    return hasExplicitPolicy ? [] : nil
}

private struct StoredGroupPermissionResolutionRow: Decodable {
    let permission: String?
    let hasPolicy: Bool

    enum CodingKeys: String, CodingKey {
        case permission
        case hasPolicy = "has_policy"
    }
}
