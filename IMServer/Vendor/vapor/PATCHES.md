# Vapor 5.0.0-beta.6 本地依赖身份对齐与版本固化

仅将 `Package.swift` 中的远程 `swift-http-server` 依赖指向同目录 `../swift-http-server`（并裁剪未使用的示例可执行目标与上游测试目标），彻底消除 SwiftPM 远程与本地同名包身份冲突警告（`Conflicting identity for swift-http-server`）并离线锁定 beta 版本；`Vapor`、`VaporMacros`、`VaporMacrosPlugin`、`VaporTesting` 源码与上游 5.0.0-beta.6 完全一致。
