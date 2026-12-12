# 当前 架构

本文描述仓库当前的 实现。实现存在不等于生产发布批准；验证等级和缺口见
[implementation status](../IM/docs/implementation-status.md)。

## 组件边界

| 组件 | 职责 | 不承担的职责 |
| --- | --- | --- |
| `IMCore` | 领域 ID、帧/命令、准入与同步规则 | 网络、数据库、UI、密钥存储 |
| 服务端 Swift package | Contracts、Application、Infrastructure、Gateway、HTTP 与 Server 组装模块；覆盖房间日志、账户/设备和 operator 控制面 | 将 broker 作为业务真相 |
| `IMActorContracts/Runtime/Cluster/Application` | 房间逻辑引用、租约激活、FIFO/回收、认证集群调用与应用生命周期 | 把内存 Actor 或 membership 当持久完成事实 |
| `IMClientKit` | Keychain 会话、独立 SQLite 同步投影、持久领域意图与公共 operation work、专属安全 journal、TLS/HTTPS 适配器 | SwiftUI 展示、直接访问服务端数据库 |
| `IMApp` | SwiftUI 状态与用户交互、依赖注入、iOS Push/文件导入边界 | 直接持有 bearer token、直接操作协议或数据库 |
| `IM` | PostgreSQL 当前 canonical schema、隔离测试 Compose、本机账户栈、Prometheus 规则与运行文档 | 生产编排或容量批准 |

## 服务端模块边界

服务端已将 Contracts、Application、Infrastructure、Gateway、HTTP 拆为独立 SwiftPM target；该阶段的验证范围见[解耦验收记录](proposals/server-decoupling-validation.md)。

- `IMServerContracts`：领域请求/结果、错误与能力接口，不暴露数据库连接或传输框架类型。
- `IMServerApplication`：资源、房间及恢复编排、纯策略和指标聚合，通过能力接口访问持久化与外部服务。
- `IMServerInfrastructure`：PostgreSQL、事务围栏、存储/消息适配器及数据库 worker。
- `IMServerGateway`：TLS/NIO 会话、公共 protobuf 映射、命令分派与帧预算。
- `IMServerHTTP`：认证提取、输入解码、业务接口调用及 HTTP 响应/文件流映射。
- `IMServer` 与 `IMActorApplication`：进程配置、具体能力接线、共享资源及启动/关闭。旧 Server 已收敛为 15 个配置和组装文件。

传输层和基础设施依赖内层契约及应用逻辑；内层不依赖旧 Server。RoomWrite 的事务内路径借用连接，事务、提交结果分类及提交后内存状态/缓存处理由明确的所有者管理。源码边界、macOS 编译、本机 Linux 六产品构建、四种应用栈模式及 G4/G6 独立进程故障验证已通过；完整故障矩阵和性能对照仍见[验收矩阵](proposals/server-decoupling-validation.md)。

## 账户网络与专属安全恢复

App 的账户 HTTP clients 共享 `SessionHTTPAuthorization` 和账户 `HTTPExecutor`；端点登记约束请求/响应大小、服务与权限边界。绝对请求期限覆盖凭据、排队及 I/O，leaf permit 只获取一次，取消后等待真实传输排空。认证恢复与 Push 条件意图保持各自 epoch/journal，业务写入不由 HTTP 自动重放。查询合并只覆盖合同允许的读取，授权 lease 不因缓存或 stale 内容延长。

远程设备撤销独立于本机退出凭据兑换：页面读取完整、最多 256 个目标的 120 秒 baseline，确认后先保存账户/当前设备绑定的 Keychain metadata，再由账户 activity 执行原 ID。重启或显式继续只核对/关闭原操作，不能刷新授权或扩大目标；页面离开仅解除观察。账号撤下会关闭旧 service 和页面写回围栏，原 journal/proof 保留。当前专属链路与最新关闭围栏待集中回归，不能据此宣称真机锁屏或端到端验收完成。

`presencePublicationControl` 是保留容量的瞬时控制，ACK 有界，不进入持久业务重放。当前协议以[版本文件](../Protocol/im_realtime/protocol_version.txt)为准。后台连接初始 publication mode 为 suppressed；前台只在当前策略允许时恢复发布，服务端持久 lease suppression 与当前隐私检查共同决定在线状态。此控制不修改账号长期偏好。

## 消息与同步事实链

```mermaid
flowchart LR
    C["App / ClientKit 持久领域意图与 operation work"] --> G["TLS/TCP send submit / recover"]
    G --> V["RoomRef / Directory"]
    C --> L["TLS gateway 同步 / 查询 / 瞬时控制"]
    L --> V
    V --> H["房间 Host / FIFO turn"]
    H --> T["PostgreSQL 原子提交"]
    T --> R["公共房间日志"]
    T --> P["个人状态事件与可靠 outbox"]
    P --> S["个人投影 / sync / snapshot"]
    S --> C
    R --> Q["按房间游标恢复"]
    Q --> C
    T -.-> N["Room Owner / Relay 签名投递"]
    N -.-> A["账号级房间变化通知"]
    A --> W["客户端持久恢复待办"]
    W --> Q
    D["授权目录 / 按 ID 状态与摘要"] --> W
    C --> O["SQLite 有效活动排序与分页"]
```

客户端先将命令写入本地 outbox；普通消息经 TLS/TCP 到达 RoomRef 和房间 Host，在 PostgreSQL 确认原子提交后返回接受结果。发送方未收到 ACK 时，生产 Gateway 按房间分片直接恢复结果；首次提交期限内查询，期限结束后显式关闭。普通内存权限发送依靠房间顺序与在途退役边界；不逐条执行旧 activation SQL 写围栏。成功与明确拒绝、显式关闭共用 `message_send_completions` 的身份唯一键；终态永久保留，避免旧请求在重发后迟到提交。完整边界见[当前发送与恢复合同](reviews/message-send-contract.md)。
部署固定一个 Room Core。它可与 Gateway 同进程运行，也可由多台独立 Gateway 通过认证后的内部传输调用。Account 以仅调用方身份访问同一个 Core。Core 的 PostgreSQL 写入代次、Gateway 扩容和异常接管见[单活 Room Core 部署](../IMServer/README.md#单活-room-core-部署)。
私聊和群聊公共内容统一保存在房间日志，普通接受消息可由 message_row 承载，读取时与 room_events 合并。
个人事件流保存成员变化、已读、偏好和单侧提示；公共消息不再按成员写入个人同步副本。
账号级通知只提示变化，丢失或覆盖失效时从目录、状态和持久游标恢复；不能把通知写出当作正文落库。
会话列表由客户端按有效活动事实维护本地排序，服务端没有活动排行恢复入口。
设计与验收边界见[会话同步实施方案](reviews/client-owned-conversation-sync-plan.md)及[当前验收](reviews/client-owned-conversation-sync-acceptance.md)。

个人 Snapshot 直接读取个人投影版本的载荷，公共消息和群公共事件由房间日志恢复。
成员撤销、个人会话、单侧提示和收藏等个人状态保留可靠个人事件及独立检查点。
消息媒体授权使用当前成员关系与接受、编辑时的权限事实；消息状态本身不授予可见性。
旧消息副本的双写、读取模式与回填任务已删除，运维见
[个人快照说明](../IM/docs/10-operations/personal-snapshot-runbook.md)。

个人事件来源队列的暂时失败继续重试，确定性失败暂停。修复后由独立 operator 服务按
来源分片、用户和事件类型进行审计重放，不跳过事件或手工推进用户序号。

## 群聊、私聊与接收策略

- 群创建将初始成员、房间和操作结果作为一项幂等写入；成员变更由 owner 授权，移除允许 owner/admin（不得移除 owner），均携带 membership revision。
- 公共事件的读取资格以当前授权及提交时成员事实为准，成员变化不能扩大历史事件的可见范围。
- 私聊和群聊公共内容统一按房间游标恢复，不提供 planner/preplanned/fanout 兼容部署模式。私聊仍执行 pair/block/陌生人策略、成员授权、冻结、容量和幂等检查；单侧受限提示进入个人事件流。
- 群成员目录不是 fan-out payload；客户端只在打开成员管理时做认证后的 seek-pagination 查询。
- 每个群成员目录条目都只携带公开 `@handle` 与显示名，并由 active-member 授权；App
  不显示内部 `user_id`。该资料随单个有界页面读取，不进入群 roster 的 fan-out 或 sync
  投影。通过 `@handle` 显式打开私聊时，客户端把该次已授权解析的资料和 direct room
  绑定到本机 SQLite，用于会话列表与详情标题；未知资料只显示“会话”。仅对 active direct
  room，Snapshot V3（projection schema 31）会重建权威的对方公开资料；打开私聊时也会写入双方各一条有界资料
  投影。显示名变更与来源事件在同一 PostgreSQL 事务内写入控制面 outbox，gateway 按接收者
  预算投递、按 checkpoint 恢复，并将控制面资料事件投递到用户当前所属分片。ClientKit
  始终优先使用该服务端同步资料，而非设备本地的显式查询缓存。群 roster 仍保持按需读取，
  不做资料 fan-out。
- 非好友可以发起私聊，但陌生人消息在服务端持久化事务中按接收方设置和窗口限额准入。默认基线为每个发送者 24 小时 3 条；接收方可关闭此类消息。
- 联系人页只展示 pending/accepted 关系的公开资料：关系本身来自本地 user-sync 投影，
  accepted/incoming/outgoing 各自以稳定 keyset 每页最多读取 50 条，资料 hydration 不越过当前页；
  名称与 handle 的包含搜索通过 trigger 维护的单字/双字 character-gram FTS5 索引执行，不扫描
  全量 profile；
  资料网络读取带 `relationship` 授权上下文并以 100 条为上限。添加、接受、拒绝、撤销、删除
  与屏蔽先进入 durable social outbox；服务端 ACK 不会乐观修改联系人列表，下一次同步投影
  才是最终可见状态。好友资料可通过幂等 direct-room 打开操作跳转到会话页。
- 撤回、编辑、reaction、read receipt、mute/freeze 与 moderation 都通过独立、幂等、可同步的命令/投影处理；UI 不以网络响应直接覆盖同步投影。

## Snapshot V3 reset

服务端以连续 checkpoint 驱动每用户 application-MVCC projection。reset 在固定 base sequence
上按稳定 keyset 生成持久化小页，不再重放完整 `user_sync_log` 或在进程内保留完整快照对象。
客户端逐页写入 SQLite shadow tables；服务端 ACK 成功后才原子替换 live projection。ACK 前崩溃
会重用本地 manifest/shadow，过期拒绝则恢复 reset 前游标，因此 generation 与 UI 投影不会分叉。
`user_sync_log` 只保留 checkpoint 之上的增量尾部与最小 replay window。有界 compactor 在
有效 token/receipt 与最小重放窗口均安全后推进
retained floor 并分批删除前缀，不扫描历史设备。新设备或低于 floor 的 cursor 在实际 pull 时
才进入 Snapshot V3；同一用户/profile/schema 可复用仍在 floor 之上的最新 artifact，再通过
增量同步追上，generation/token/receipt 仍逐设备隔离。已撤销设备的 cursor 与 capability 由
housekeeping 分批删除。控制投影的稳定
幂等结果单独保存在 `user_projection_effects`，不再依赖可裁剪日志。

## 资源系统演进

客户端制备聊天缩略图、视频封面和头像。原件与变体分别记录身份、长度和摘要。聊天原件通过校验后可以绑定消息，选配预览使用独立的持久重试队列。个人和群头像必须完成 128 与 256 像素双档的校验。服务端负责权限、内容安全、可信摘要与对象生命周期，业务消息不携带物理地址。

账号内的文件账本按内容复用字节，按消息、收藏 ID 或头像上下文核验访问权。原生播放器与下载器通过同一个 `MediaRangeCore` 协调读取，带可信清单的文件按块验证后播放。系统后台任务只能接管明确授权的区间或整件，收件与发布分开。客户端独立构建使用[经过校验的内核快照](../IMClientKit/Vendor/MediaRangeCore/SHA256SUMS)。具体交互和异常恢复见[客户端资源中心蓝图](proposals/client-resource-center-blueprint.md)。

本人资料写入采用强类型字段 patch 与持久意图；服务端在相同操作锁下提交或关闭，永久原回执与最新资料快照分开，具体范围见[本人资料当前合同](proposals/resource-system-implementation.md#个人资料更新恢复与头像保留)。这条领域链路不代表全部应用弱网工作已经收敛。

个人资料及头像新增按上下文批量读取的路径，由 control/profile 权威和 room Actor 共同核验。旧的同步资料与部分查询入口仍存在，迁移尚未完成。小图分发具有鉴权后的共享缓存与请求合并，但作者资料补充、跨接收者授权合批、真实 CDN 与万人突发验收仍未完成。

最新实现边界、实测记录和未完成要求见[资源系统实施记录](proposals/resource-system-implementation.md)，完整设计见[资源系统方案](proposals/resource-system-design.md)。这些改动尚不构成完整资源系统或生产容量批准。

## 当前实时投递

当前服务端不依赖 NATS。房间实时正文与提交头由物理 Room Owner 的签名 Relay 推送到负责设备连接的 Gateway；账户覆盖由成员目录建立，客户端详情订阅表达当前查看兴趣。
投递权限、代次和连续水位由当前授权合同约束，写出实时帧不表示客户端已经持久化。
丢失、断线或覆盖重建时，客户端继续以持久房间游标恢复。
实现边界见[房间 Relay 实现](reviews/room-subscription-relay-implementation.zh-CN.md)与[账户在线覆盖](reviews/account-membership-incremental-audit.md)。

## 文档使用方式

- 想找某个主题当前生效的合同：查看 [合同索引](reviews/README.md)。
- 想了解设计决定：查看 [ADR register](../IM/docs/ADR-REGISTER.md)。
- 想判断能力和证据等级：查看 [implementation status](../IM/docs/implementation-status.md)。
- 想知道 47 项问题哪些还开着：查看 [问题状态表](reviews/status.md)；整改过程的逐批记录在
  [历史时间线](https://github.com/Yyilin001/IMMonorepo/blob/21fb3cc8/docs/reviews/archive/2026-09-05-remediation-timeline.md)，不代表当前状态。
- 想运行本机账户栈：查看 [IMApp README](../IMApp/README.md) 或 [IMServer README](../IMServer/README.md)。
- 想处理 paused durable work、观察指标或配置静态用户分片：从 [文档入口](../IM/docs/README.md) 进入对应 runbook。
