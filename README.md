# IM

IM 是使用 Swift 构建的即时通信项目，包含 原生 iOS 客户端及其客户端库、TLS 消息网关、账户服务和 PostgreSQL 持久化实现。当前运行链路使用下列模块，不依赖历史协议、数据存储、凭据或本地缓存。

项目工具链固定为 Swift 6.4.2。iOS 使用 Xcode 27.2，Linux 服务端使用同版本的开源编译器。

## 项目组成

| 路径 | 职责 |
| --- | --- |
| `IMApp/` | iOS SwiftUI 应用与依赖组装。 |
| `IMCore/` | 领域类型、帧与命令规则，以及准入、扇出和同步约束。 |
| `IMClientKit/` | iOS 客户端库，负责设备 Keychain 会话、SQLite 同步投影、持久化客户端发件箱，以及 TLS/HTTPS 传输。 |
| `IMAdminWeb/` | Web 管理后台：管理员登录、用户查询、账户禁用与操作审计；配置见其 README。 |
| `IMServer/` | TLS 网关、PostgreSQL 存储、账户与设备服务，以及仅监听回环地址的运维服务。 |
| `IM/` | PostgreSQL 权威结构、隔离测试与本地服务的 Compose 配置、脚本、告警规则，以及设计和运维文档。 |

## 文档说明

项目自有文档以中文为主；命令、配置项、协议字段和代码标识符保留原名。第三方源码的许可证和上游文档保留原文。

- [文档入口](docs/README.md)：当前状态、权威合同与历史记录的查询方式。
- [当前系统架构](docs/current-system-map.md)：组件边界、持久化投递链路、群聊语义与签名 Actor 投递。
- [当前合同索引](docs/reviews/README.md)：各主题的权威合同。
- [当前问题状态](docs/reviews/status.md)：47 项已登记问题的状态与关闭依据。
- [文档入口](IM/docs/README.md)：设计决定、实施证据、容量合同与运维手册。
- [iOS 应用](IMApp/README.md)：原生客户端开发流程与发布配置。
- [网关](IMServer/README.md)：网关、账户服务与运维服务配置。

## 本地开发

客户端按账号管理资源，聊天图片、封面和头像由设备制备。播放与完整下载共用 [MediaRangeCore](IMClientKit/Vendor/MediaRangeCore/Package.swift)。该产品来自 [HttpProxy](https://github.com/Yyilin001/HttpProxy)，IM 固定其源码、许可证和测试的 SHA-256 快照，独立构建时无需检出代理仓库或链接 NIO。调整内核时先在 HttpProxy 根目录运行 `swift test`，再在本仓运行 `python3 scripts/sync_media_range_core.py --update` 及 `python3 scripts/sync_media_range_core.py --compare`。默认两个仓库放在同一父目录下，其他布局可指定 `--upstream`。

使用 Xcode 运行原生 iOS 客户端，并单独启动其隔离的本地依赖：

```sh
bash IM/scripts/run_local_account_stack.sh
bash IM/scripts/verify_local_account_stack.sh
```

本地服务仅在 Mac 回环地址发布 `https://localhost:8443` 和 `localhost:7443`。

本地默认使用一个 Gateway/Core 进程和一个 PostgreSQL 主库。房间和用户数据共用 `im` 库，Gateway 持有独占的房间写入代次，Account 与 Operator 通过固定 Core 地址执行房间命令。普通停机先排空连接、后台任务和房间后再清除写入标记。异常恢复步骤与接入 Gateway 的扩展方式见 [单活 Room Core 部署](IMServer/README.md#单活-room-core-部署)。

这个默认拓扑使用独立的 `local-single-core-postgres` 卷和 `IM/local-room-actors/single-core` 配置目录，作为新的本地环境启动。

脚本会在 `IM/` 下生成仅用于本机的密钥和 CA。验证 HTTPS 账户流程前，需将
`IM/local-ca/root.crt` 导入所选模拟器并启用信任。

## 验证

```sh
# 原生 ClientKit 编译与测试目标构建
xcrun --toolchain XcodeDefault swift build --build-tests \
  --package-path IMClientKit --jobs 4

# Core、Server 与可丢弃 PostgreSQL 的隔离回归
docker compose -f IM/docker-compose.isolated-tests.yml \
  run --rm --build swift-tests

# 可丢弃数据库的权威结构检查与逻辑恢复演练
bash scripts/test_postgres_schema_bootstrap.sh
bash IM/scripts/test_postgres_logical_restore.sh
```

隔离回归还会检查 Protobuf 生成代码、本地环境合同、数据库结构就绪检查、文档链接、
Prometheus 规则和运行时环境示例。当前本地验证证据与容量边界见
[实施状态](IM/docs/implementation-status.md)。
