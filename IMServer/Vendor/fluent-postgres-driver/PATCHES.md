# FluentPostgresDriver 本地依赖身份对齐

仅将 `Package.swift` 中的远程 `postgres-kit` 依赖指向同目录 `../postgres-kit`，使整条 PostgreSQL 驱动依赖链统一指向本地 `Vendor/postgres-nio`，消除 SwiftPM 身份冲突警告；`Sources/FluentPostgresDriver` 源码与上游版本完全一致。
