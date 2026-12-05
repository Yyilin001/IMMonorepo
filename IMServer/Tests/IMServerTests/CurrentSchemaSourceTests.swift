import Foundation
import Testing

@Suite("current schema source")
struct CurrentSchemaSourceTests {
    @Test("the unreleased server ships a current schema without historical upgrade SQL")
    func currentSchemaWithoutUpgradeChain() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let files = FileManager.default
        #expect(files.fileExists(atPath: repository.appending(path: "IM/sql/schema.sql").path))
        let rootSQLFiles = try files.contentsOfDirectory(atPath: repository.appending(path: "IM/sql").path)
        #expect(rootSQLFiles.filter { $0.hasPrefix("migrate-") && $0.hasSuffix(".sql") }.isEmpty)
        let schema = try String(contentsOf: repository.appending(path: "IM/sql/schema.sql"), encoding: .utf8)
        #expect(!schema.contains("CREATE TABLE im.message_operation_closures"))
        #expect(!schema.contains("CREATE TABLE im.direct_message_denials"))
        let journal = try String(contentsOf: repository.appending(path: "IM/sql/realtime-change-journal.sql"), encoding: .utf8)
        #expect(!journal.contains("ADD COLUMN IF NOT EXISTS"))
        for directory in ["IM/sql/migrations", "IM/sql/changes"] {
            let url = repository.appending(path: directory)
            guard files.fileExists(atPath: url.path) else { continue }
            let sqlFiles = try files.contentsOfDirectory(atPath: url.path)
                .filter { $0.hasSuffix(".sql") }
            #expect(sqlFiles.isEmpty, "Historical schema upgrades are outside the current contract: \(sqlFiles)")
        }
    }
}
