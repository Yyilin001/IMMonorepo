# Swift HTTP Server 0.6.0 本地链接修正

源码来自 [0.6.0](https://github.com/swift-server/swift-http-server/tree/05e8e27c0baadad1f9e7740abf321bbbf806dbad)，沿用 Apache 2.0 许可证。包清单、默认 traits、测试和其余源码均与该修订一致。[UPSTREAM.json](UPSTREAM.json) 记录原始修订、修改前的文件摘要，以及当前纳入文件的 SHA-256。

在 macOS arm64、Xcode 27.2 和 Swift 6.4.2 的 Release 构建中，Vapor 的 `RequestBodyStream` 引用了 `NIOHTTPServer.Reader.State` 和 `State.Reading` 的类型元数据访问器。Swift Build 生成的 `NIOHTTPServer.o` 已将这两个符号设为文件私有，最终链接失败。

本地只在这两个内部类型上添加 `@usableFromInline`，向优化后的跨模块调用方提供链接所需的符号。请求体读取、缓冲区、协议选择和编译优化级别均保持原样。上游版本或工具链修复后，可移除根包中的本地依赖，用未打补丁的依赖重跑默认 macOS Release 构建和真实 HTTP 请求测试。

SwiftPM 6.4.2 会提示本地路径与 Vapor 声明的远程包具有相同的包标识，构建使用根包提供的本地副本。工具链提示未来可能将此警告升级为错误，更新 SwiftPM 时应重新验证这项覆盖。
