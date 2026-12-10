# PostgresKit 2.16.1 本地依赖身份对齐

仅将 `Package.swift` 中的远程 `postgres-nio` 依赖指向同目录 `../postgres-nio`，消除 SwiftPM 远程与本地同名包身份冲突（`Conflicting identity for postgres-nio`）；`Sources/PostgresKit` 业务源码与上游 2.16.1 完全一致。
