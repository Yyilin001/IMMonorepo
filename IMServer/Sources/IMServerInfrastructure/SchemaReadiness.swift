import FluentKit
import SQLKit

public enum SchemaReadinessError: Error, Equatable, Sendable { case unavailableTable(String), unsupportedDatabase }

/// 全新 schema 的启动闸门。
///
/// 它把 schema 供应变为部署前置条件，避免在 TLS 监听已经开始接受已认证流量之后
/// 才发现缺表或关键结构漂移。所有检查均从 `IM/sql/schema.sql` 与
/// `IM/sql/schema_contract.sql` 单一真源生成，见 `scripts/sync_schema_contract.py`。
public enum SchemaReadiness {
    public static let currentSchemaID = "im-current-104"

    public static func verify(database: any Database, schema: String = "im") async throws {
        guard database is any SQLDatabase else { throw SchemaReadinessError.unsupportedDatabase }
        guard isValidSchemaIdentifier(schema) else {
            throw SchemaReadinessError.unavailableTable(schema)
        }
        // 即使调用方只请求 withConnection，Fluent 固定的连接也会报告
        // inTransaction，因此 transaction() 会跳过 BEGIN，SET LOCAL 也不会生效。
        // 须显式恢复这个固定会话；普通连接池句柄则使用真正的事务。
        if database.inTransaction {
            guard let sql = database as? any SQLDatabase else {
                throw SchemaReadinessError.unsupportedDatabase
            }
            guard let original = try await sql.raw("SELECT current_setting('search_path') AS path")
                .first(decoding: SearchPathRow.self)?.path else {
                throw SchemaReadinessError.unsupportedDatabase
            }
            try await sql.raw("SELECT set_config('search_path', '', false)").run()
            do {
                try await verifySchema(sql: sql, schema: schema)
                try await sql.raw("SELECT set_config('search_path', \(bind: original), false)").run()
            } catch {
                try? await sql.raw("SELECT set_config('search_path', \(bind: original), false)").run()
                throw error
            }
            return
        }
        // schema 位于 search_path 时，pg_get_constraintdef 和 pg_get_indexdef
        // 会省略 schema 限定符。SET LOCAL 只在就绪检查期间改变目录呈现；
        // PostgreSQL 会在提交或回滚时恢复路径。
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw SchemaReadinessError.unsupportedDatabase
            }
            try await sql.raw("SET LOCAL search_path TO ''").run()
            try await verifySchema(sql: sql, schema: schema)
        }
    }

    private static func verifySchema(sql: any SQLDatabase, schema: String) async throws {
        let relationArrayLiteral = SchemaContractChecks.requiredTables
            .map { "'\($0)'" }
            .joined(separator: ", ")
        if let missing = try await sql.raw("""
            SELECT expected.name AS missing
            FROM unnest(ARRAY[\(unsafeRaw: relationArrayLiteral)]) WITH ORDINALITY AS expected(name, ord)
            WHERE to_regclass(\(bind: schema) || '.' || expected.name) IS NULL
            ORDER BY expected.ord
            LIMIT 1
            """).first(decoding: MissingRelationRow.self) {
            throw SchemaReadinessError.unavailableTable("\(schema).\(missing.missing)")
        }

        let rotationPeriod = String(PostgresControlPlaneHousekeepingStore.housekeepingRotationPeriod)
        for check in SchemaContractChecks.checks {
            let renderedSQL = check.sqlTemplate
                .replacingOccurrences(of: "{{schema}}", with: schema)
                .replacingOccurrences(of: "{{housekeeping_rotation_period}}", with: rotationPeriod)
            guard let row = try await sql.raw("\(unsafeRaw: renderedSQL)")
                .first(decoding: ContractCheckRow.self), row.ok else {
                throw SchemaReadinessError.unavailableTable("\(schema).\(check.tag)")
            }
        }
    }

    static func verifyRoomRecoveryFence(sql: any SQLDatabase, schema: String) async throws {
        guard isValidSchemaIdentifier(schema) else {
            throw SchemaReadinessError.unavailableTable(schema)
        }
        guard let fence = try await sql.raw("""
            SELECT EXISTS (
                SELECT 1 FROM \(unsafeRaw: schema).room_recovery_topology WHERE singleton = true
            ) AND (
                SELECT count(*) = 2 FROM pg_trigger
                WHERE tgrelid = to_regclass(\(bind: schema + ".rooms"))
                  AND NOT tgisinternal AND tgenabled IN ('O', 'A')
                  AND tgfoid = to_regprocedure(\(bind: schema + ".invalidate_room_recovery_topology()"))
                  AND (tgname, tgtype::integer) IN (
                      ('rooms_recovery_fence', 29),
                      ('rooms_recovery_truncate_fence', 32)
                  )
            ) AS ok
            """).first(decoding: ContractCheckRow.self), fence.ok else {
            throw SchemaReadinessError.unavailableTable(schema + ".room_recovery_topology[fence]")
        }
    }

    private static func isValidSchemaIdentifier(_ schema: String) -> Bool {
        schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil
    }
}

private struct MissingRelationRow: Decodable { let missing: String }
private struct ContractCheckRow: Decodable { let ok: Bool }
private struct SearchPathRow: Decodable { let path: String }
