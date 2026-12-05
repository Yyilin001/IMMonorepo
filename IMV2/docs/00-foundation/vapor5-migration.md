# Vapor 5 beta 迁移

本分支从 `main` 的 `cd8b77c361cfc2eb7a81850487db0e786b33398d` 开始，迁移范围为 HTTP 框架、数据库资源归属、服务生命周期、测试和构建环境。不包含分布式 Actor 改造。

## 工具链与依赖

- Server 使用 Swift 6.4.2。Vapor `5.0.0-beta.6` 的包清单要求 macOS 27，Linux 继续使用 Swift 6.4.2 Jammy。客户端 SDK 的最低系统版本保持不变。
- 服务端锁定 Swift HTTP Server 0.6.0、SwiftNIO 2.104.0、FluentKit 1.57.0 和 Swift Crypto 5.2.0。HTTP/3 的 `UnstableHTTP3` trait 保持关闭。
- 独立 Core 允许 Swift Crypto 3.9 至 6.0 之前的版本。Core 和 ClientKit 的独立锁文件继续使用 Crypto 3.15.1。
- 本地 PostgresNIO 1.33.1 保留消息写入路径补丁，包清单允许 Crypto 5。源码校验见 `UPSTREAM.json`，各项修改见[驱动补丁说明](../../../IMV2Server/Vendor/postgres-nio/PATCHES.md)。本次解析使用 Swift Collections 1.7.6 和 Swift Async Algorithms 1.1.7。
- Docker 和 CI 的构建镜像为 `swift:6.4.2-jammy`，部署使用 `swift:6.4.2-jammy-slim`。两个镜像的摘要分别固定在 [Dockerfile](../../Dockerfile.account) 中。
- 正常构建与测试使用 `--disable-automatic-resolution`。升级 beta 或其依赖时必须显式更新锁文件，再执行本页的验证。

## beta.6 升级验证（2026-12-05）

- 服务端精确固定到 [Vapor `5.0.0-beta.6`](https://github.com/vapor/vapor/releases/tag/5.0.0-beta.6)（`52603874`）。MultipartKit 从 `5.0.0-beta.2` 升到上游要求的 `5.0.0-beta.3`。上游为规避 SwiftPM 问题精确固定了 Swift Collections `1.7.6`，与仓库原有锁定版本一致。其余依赖版本没有变化。
- `Vapor.File.data` 现使用 Foundation 的 `Data`。现有本地媒体上传路由通过 `request.body.forEachChunk` 读取请求体，不使用该类型，本次无需改变媒体协议、请求体大小限制或存储实现。
- macOS 27.2.1 arm64 和 Linux Jammy arm64 均使用 Swift 6.4.2 与锁文件完成整个服务端包的 Release 构建。两个平台各通过 29 组、108 项 Debug 定向回归，涵盖真实 HTTP、认证路由、流式媒体上传下载和请求体大小限制。
- 两端均在独立 PostgreSQL 16 数据库中先加载 [服务端表结构](../../sql/schema.sql)，再运行普通与分片上传的续签、确认和归属隔离测试。Linux 上另行尝试编译 Release 测试模块时超出 20 GiB 虚拟机的可用内存。此次未运行真实 OSS 或吞吐压测。

## beta.5 升级验证（2026-12-03）

- 服务端精确固定到 Vapor 官方标签 `5.0.0-beta.5`（`8671b050`）。沿用现有路由和显式请求体大小限制。真实 HTTP 测试通过 `Request.version` 检查默认监听器收到 HTTP/1.1 请求。
- Xcode 27.2 默认 Release 构建在链接 Vapor 请求体代码时缺少两个类型元数据符号。仓库保留了 Swift HTTP Server 0.6.0 的源码，只为 `Reader.State` 和 `State.Reading` 增加 `@usableFromInline`。可用 `python3 scripts/check_v2_swift_vendors.py` 离线验证两个本地依赖的文件和摘要。详见 [HTTP Server 补丁说明](../../../IMV2Server/Vendor/swift-http-server/PATCHES.md)。
- macOS 27.2.1 arm64 和 Linux Jammy arm64 均以 Swift 6.4.2 通过整个服务端包的 Release 构建，命令为 `swift build --disable-automatic-resolution -c release --package-path IMV2Server`。独立 Core 的 205 项测试全部通过，Core 和 ClientKit 的独立锁文件逐字节保持一致。
- 两端各选取 40 组、214 项服务端回归，覆盖真实 HTTP、认证、流式响应、请求体大小限制及 PostgreSQL。每次运行均创建并清理 11 个临时数据库，Linux 的跨容器连接使用 PostgreSQL 16.16 SCRAM-SHA-256 认证。macOS 有 213 项通过，Linux 有 212 项通过，另以普通用户单独跑通了 root 环境跳过的目录权限用例。两端都未运行需要真实云凭据的 OSS 用例。本轮没有运行吞吐压测。

## beta.3 升级验证（2026-10-11）

- Vapor 固定为 `5.0.0-beta.3`；锁文件同步更新 Swift HTTP Server 0.3.0 与 SwiftNIO 2.104.0，数据库驱动及 Crypto 版本保持不变。
- beta.3 移除旧的 `Environment.get` 接口；测试改为通过 `ProcessInfo.processInfo.environment` 读取进程环境，生产业务实现没有新增兼容包装。
- macOS / Swift 6.4 下，使用锁文件完成服务端全部 Release 产品构建；HTTP 路由、认证边界、监听冲突、取消、流式响应关闭与数据库资源管理相关的 102 个测试（28 个套件）通过。
- 本轮没有启用真实 PostgreSQL 集成测试。Docker 守护进程未运行，Linux 容器验证未执行；以上结果不代表性能压测通过。

## 运行时归属

`V2DatabaseResources` 显式持有 FluentKit `Databases`、驱动线程池和事件循环所有权。三个服务根据原有配置创建数据库事件循环，再将其借给资源容器；最终由入口关闭事件循环。并发关闭调用等待同一个清理任务。

`V2EventLoopDatabasePool` 在每个数据库事件循环上创建句柄；原有 `V2EventLoopBalancedDatabase` 继续分配独立操作，并使 transaction、withConnection 和 withSession 留在同一底层数据库句柄。生产连接预算、业务 SQL 和会话参数保持原有配置，继续执行 schema/session/capacity readiness。

Schema readiness 在读取 PostgreSQL catalog 时临时使用空 `search_path`，使约束和索引定义的限定名稳定；检查结束后恢复连接原来的路径。这样本地账户栈中与 schema 同名的 `im_v2` 登录角色也能通过同一契约检查。此修正不修改 canonical schema，也不设置全局连接搜索路径。

`V2HTTPService` 管理 Vapor 服务的运行作用域。通过只含空 `InMemoryProvider` 的 `ConfigReader` 保持已验证监听配置的权威性，防止通用 `HOSTNAME`、`PORT` 或命令行参数覆盖账户、Operator 和 metrics 的回环地址。只有 `listeningAddress` 成功后才报告绑定完成。

停止流程等待 HTTP 请求和响应流完成，再释放它们依赖的资源。账户服务随后取消后台任务、等待密码线程池结束、关闭数据库与事件循环；Gateway 同时管理自身 TLS listener、后台任务、broker 和连接。后台任务超过退出期限时以失败状态终止进程，不在仍运行的事务下方释放数据库资源。

## HTTP 契约

- 使用 HTTPTypes 的 method、status 和 header 类型；请求和响应按 Vapor 5 的值语义处理。
- 身份缓存通过请求认证容器保存，重复 edge proof 和客户端地址头仍拒绝，身份不得跨请求共享。
- JSON body 使用异步读取，保留原有 1/8/16 KB 等路由上限和 413 状态优先级；错误正文和日志继续脱敏。
- Vapor 5 的 `collect()` 不会重新限制已缓冲请求体；注册取消与凭据撤销路由收集后仍显式检查 1 KiB，使超限 JSON 和表单都优先返回 413。
- 本地媒体上传逐块写 staging 文件、计算实际字节数并显式 flush，校验长度后提交；失败与取消丢弃 staging 对象。
- 下载使用 Application 的 FileIO，保留签名 URL、Range、no-store 与二进制响应约定。
- 自建 NIO TLS、Protobuf、压缩帧、DTO、密钥格式和数据库 schema 均不随此次迁移改动。

## 验证入口

本节末尾的验收数字来自 Vapor beta.2。各次升级的验证结果分别记录在上方对应版本的章节中。

本次迁移按约定以本地 Linux 容器作为最终验收环境。隔离测试栈提供三个 PostgreSQL 实例和 NATS，源码只读挂载，构建产物写入独立 volume。迁移重点回归可使用：

```bash
docker compose -p imv2-vapor5-check -f IMV2/docker-compose.isolated-tests.yml \
  run --build --rm \
  -e 'V2_TEST_PACKAGES=IMV2Core IMV2Compression IMV2Server' \
  -e 'V2_SERVER_TEST_FILTER=V2Vapor|V2Password|V2Authenticated|V2Redacted|V2HTTPServiceTests|V2DatabaseResourcesTests|V2EventLoopDatabasePoolTests|V2PostgresGatewayAuthenticatorTests|V2PrometheusTelemetrySinkTests|V2GatewayDomainCommandHandlerTests|V2TaskDrainDeadlineTests|RuntimeConfigurationTests|V2RealNATSRoomWakeTests|PostgresV2NATSInstallationTests|PostgresV2RoomRecoverySchemaTests|registrationCancellationDeadlineAfterLock|editPolicyCommitOrdering|oppositeForwardsUseCanonicalRoomLocks|groupPolicySurvivesReceiptCleanup' \
  swift-tests
```

完整隔离测试入口继续保留，按需要执行；本次不把全量容量套件作为验收条件：

```bash
docker compose -p imv2-vapor5-check -f IMV2/docker-compose.isolated-tests.yml \
  up --build --abort-on-container-exit --exit-code-from swift-tests swift-tests
```

测试完成后可用同一个项目名执行 `down --volumes`，清理这次隔离验证创建的数据库和构建缓存。本地账户栈另外验证 TLS 账户接口、网关收发、32 MiB 媒体传输和进程退出。原生测试命令保留供开发时使用：

```bash
swift test --disable-automatic-resolution --package-path IMV2Core
swift test --disable-automatic-resolution --package-path IMV2Compression
swift test --disable-automatic-resolution --package-path IMV2ClientKit --no-parallel
swift test --disable-automatic-resolution --package-path IMV2Server --no-parallel
bash scripts/check_v2_protobuf_generated.sh
bash IMV2/scripts/test_v2_local_environment_contract.sh
bash scripts/check_v2_schema_readiness_tables.sh
bash scripts/check_v2_runtime_env_examples.sh
bash scripts/check_v2_document_links.sh
bash scripts/check_v2_document_structure.sh
```

真实 PostgreSQL 测试必须提供 primary、secondary、control 三个不同的可丢弃数据库 URL，以及 `IMV2_POSTGRES_TEST_DATABASE_IS_DISPOSABLE=1`、`IMV2_REQUIRE_CROSS_STORE_POSTGRES_TESTS=1`；跨实例验证的 primary 与 secondary 使用不同 PostgreSQL 实例。没有数据库变量时的绿色测试结果不证明事务、物理连接或跨 store 行为。

原 PostgreSQL 集成测试拆分为同一个 `.serialized` suite 的多个文件，323 个测试的注解、参数和正文保持一致。Linux debug 测试按单文件批次编译并保留行号调试信息，以控制 Swift 6.4 为大型参数化测试生成 DWARF 的内存开销；生产目标的调试信息设置不受影响。

大型测试模块的编译仍需充足资源：本地 8 GiB、禁用 swap 的容器会在转发集成测试文件上 OOM；允许交换空间后该文件编译完成，观察到约 5 GiB swap 峰值。此资源需求属于测试编译，不能当作服务运行内存预算。

Linux 的 NIO FileSystem 可以用 `O_TMPFILE` 写入匿名暂存文件，上传中没有目录项。取消上传测试同时观察本次测试目录下的文件和 `/proc/self/fd` 中的暂存描述符，并确认取消后两者均被清理。

`V2TelemetryEvent` 使用 `indirect enum`。原始枚举在 Linux Swift 6.4 的 `-O` 构建中，经异步遥测调用可稳定触发崩溃；独立复现不依赖数据库、TLS 或跨模块边界。仅改变枚举存储方式后，10 组各 10 万次调用均保持准确计数。该兼容处理保留原有事件、值语义和 `Sendable`；未来升级工具链时应先重跑独立复现与 Release 网关链路，再考虑移除。现有证据尚不足以断言具体的编译器内部根因。

额外验证包括 Core 在 Crypto 4.5.2 下的同一套契约测试、HTTP 真实 socket 流和取消、Linux release 产品构建与进程停止、现有本地账户栈联调。本次内部项目迁移不以生产容量测试、原生 A/B 或真实设备回归为验收条件，也不从单元测试耗时推导容量结论。

已完成的本地 Linux 测试结果：Core 129 个测试、Compression 8 个测试、Server 迁移重点回归 257 个测试（41 个套件）全部通过。Server 结果包含真实 PostgreSQL、NATS 及重启场景，不是完整 Server 套件的通过声明。

最终统一 Release 镜像 `edfa08e79209` 已通过默认 PostgreSQL `search_path` 下的三服务启动、完整账户/TLS 网关冒烟，以及 32 MiB 媒体上传下载、Range、慢读和断连暂存清理。Account、Operator、Gateway 收到停止信号后均在 1 秒内以状态 0 退出，无 OOM。

本地栈重启使用 `IMV2/scripts/run_v2_local_account_stack.sh` 的既定顺序：Account/Operator、重新创建 Nginx、再创建 Gateway。Nginx 共享 Account 的网络命名空间；只重启 Account 而保留旧 Nginx，可能使宿主机 HTTPS 端口失效。

## 回退边界

保留上述 main 提交和对应锁文件、独立镜像标签及配置。此次迁移不执行 schema migration；回退恢复 main 的代码或镜像与配置。候选版本写入的数据仍需由 main 实际读取验证，不能仅凭无 schema diff 宣称回退完成。

## 上游依据

- [Vapor beta.6 完整变更](https://github.com/vapor/vapor/compare/5.0.0-beta.5...5.0.0-beta.6)
- [Application 生命周期](https://github.com/vapor/vapor/blob/5.0.0-beta.6/Sources/Vapor/Application.swift)
- [VaporTesting](https://github.com/vapor/vapor/tree/5.0.0-beta.6/Sources/VaporTesting)
- [FluentKit 1.57.0](https://github.com/vapor/fluent-kit/tree/1.57.0)
