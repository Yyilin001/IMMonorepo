# 测试有效性治理：盘点与判定规则

首轮审阅：2026-09-25；第二轮基线：2026-12-05。范围为当前工作区的 Swift 测试源码；本记录是测试治理台账，不是全套业务验收结果。工作区已有的文档与 Server 改动不属于本轮测试结论。

## 判断标准

“编译通过”只证明类型、访问控制、泛型约束和穷尽性等静态条件。即使输入已经是强类型，自定义初始化器、计算属性和协议适配器仍可能在运行时错误地校验、转换或保存值。每项测试先写出**它能发现而编译不能发现的故障**，再决定去留：

| 分类 | 处理 | 例子 |
| --- | --- | --- |
| 纯静态保证 | 删除运行时断言，保留生产调用方的编译覆盖 | 两个不同的无关联值 enum case 由编译器合成的 `Equatable` 比较必然不等；同一强类型参数不能以其他 ID 类型传入 |
| 构造、解析和弱输入边界 | 保留针对有效值、拒绝值与临界值的测试 | `UInt64` 到 PostgreSQL `bigint` 的范围、JSON/protobuf/SQLite 解码、URL 与文本策略 |
| 领域决策与状态变化 | 保留结果和无副作用断言 | 授权、准入、幂等、取消、重试与版本竞争 |
| 跨进程、存储、网络或 UI 边界 | 保留该边界的独立证据；若两个测试走同一入口和断言，再合并 | 数据库事务回滚、实际序列化、连接生命周期、页面可见状态 |
| 只回读固定输入或重复同一边界 | 查找唯一故障信号；没有时删除或合并 | 第二份相同构造器的固定值回读测试 |

删除前必须对照生产实现和其他测试；仅凭测试名短、断言少、没有直接 `#expect`，或与另一层名字相似，均不能判为无效。特别是“非法状态不可表示”成立的前提是所有入口只能构造受限类型；若类型仍有公开原始值初始化器、解码器或数据库恢复入口，应测试这些弱输入边界。

## 首轮证据

清理前的源码盘点有 Core 40 个测试 Swift 文件 / 129 个 `@Test`、Compression 1 / 8、ClientKit 110 / 669、Server 254 / 1387、App 单元测试 38 / 237。文件和注解数量只用于安排审阅工作量，不代表有效性或覆盖率；App 的 UI/E2E 目标另行审阅。

本轮用静态筛选找出没有直接断言的参数化测试，并逐一检查：ClientKit 的 `ProjectionRecoveryBoundsTests` 和 `PendingCommandRecoveryBoundsTests` 共 4 个入口把断言放在共享辅助函数中；Server 的 `AccountRoomGatewayTests.protocolLifecycle` 委托给完整协议场景，`ActorAuthenticationTests.readerCandidateAdmission` 以认证是否抛错验证入口。它们均不是“无断言即可删除”的证据。按规范化函数体搜索未发现完全相同的 `@Test` 实现，但不能据此排除语义重复。

| 结论 | 证据与处理 |
| --- | --- |
| 已删除一项重复的固定值回读测试 | `MessageWithdrawalTests.commandValue` 只构造一个合法 `WithdrawMessageCommand` 并回读版本 `1` 与操作 ID；同一构造器的越界拒绝、合法版本 `1`/`Int64.max` 的接受与精确保存已由 [`CommandRevisionBoundsTests`](../../IMCore/Tests/IMCoreTests/CommandRevisionBoundsTests.swift) 验证。操作 ID 的领域类型由签名约束，原测试没有额外的跨边界故障信号。此处是**重复证据**，并非声称编译器会验证自定义初始化器的所有赋值。 |
| 已删两条纯类型恒真断言 | [`RoomRequestTests`](../../IMServer/Tests/IMActorContractsTests/RoomRequestTests.swift) 中两个不同无关联值的 response case 不等断言。保留同一测试的 JSON round-trip，后者证明运行时编码、解码与区分结果，编译不能替代。 |
| 已收窄一项测试宣称 | [`ActorAuthenticationTests`](../../IMServer/Tests/IMActorClusterTests/ActorAuthenticationTests.swift) 原 `readersPrivacyBoundary` 只证明签名后的候选查询通过 Actor 会话认证，并未执行控制面的隐私过滤；测试现按实际证明范围命名。隐私过滤由 `RoomRefClientsTests` 及 PostgreSQL 集成场景另行覆盖。 |
| 保留领域边界测试 | [`MessageMutationResultBoundsTests`](../../IMCore/Tests/IMCoreTests/MessageMutationResultBoundsTests.swift) 覆盖零、`Int64.max` 与溢出值；[`ProfileStorageTypesTests`](../../IMClientKit/Tests/IMClientKitTests/ProfileStorageTypesTests.swift) 注入 SQLite `REAL` 并核对失败时事务状态。这些故障由运行时数据决定。 |
| 保留看似旧模型的状态测试 | [`MessageProjectionStateTests`](../../IMServer/Tests/IMServerTests/MessageProjectionStateTests.swift) 名称含“projection state”，但生产写入、编辑、撤回、内容审核和消息版本仓库仍引用该状态类型；它不是可按旧扇出名称直接删除的孤儿测试。 |
| 保留协议和认证测试 | [`ActorAuthenticationTests`](../../IMServer/Tests/IMActorClusterTests/ActorAuthenticationTests.swift) 虽使用类型化请求，仍实测签名篡改、重放、权限和会话上限。测试名称中的“typed”不等于编译期即可证明。 |
| 修复一项并发测试的虚假失败 | [`GatewayDomainCommandHandlerTests`](../../IMServer/Tests/IMServerTests/GatewayDomainCommandHandlerTests.swift) 中 room-log 预留测试用 5 毫秒等待队列跨过 handler 构造与调用；并行测试负载下等待者可能提前超时，随后无条件释放未持有的许可并触发 precondition。将该测试的排队期限放宽至 5 秒，并仅在确实获准时释放许可；队列已满时的 handler 响应仍须立即断言为 `SERVER_BUSY`。 |

## 后续逐项审阅顺序

1. **Core 与 ActorContracts：** 对每个值类型测试标注静态保证、运行时校验或值变换。优先合并纯字段回读；保留解析、错误、边界和状态机用例。
2. **ClientKit：** 从 `*BoundsTests`、DTO 与 SQLite 恢复测试开始，核对同一约束是否分别由 Core 构造、wire 解码和数据库恢复独立触发。不同弱输入入口不因规则相同而视为重复。
3. **Server：** 对服务单测和 PostgreSQL 集成测试做“入口—提交点—失败信号”映射。只删除同一入口、同一故障注入、同一可观察结果的重复用例；保留真实事务、路由和恢复证据。
4. **App、UI/E2E：** 检查 Store 测试是否只验证同步转发，以及 UI 测试是否覆盖用户可见的状态或系统交互；按实际设备与权限边界保留必要验收。

每次清理记录被删测试、原断言、保留下来的证据和所运行的最小验证。若独立故障信号不能证明重复，暂列“待核对”，不按文件数或测试数设删除指标。

## 测试框架边界

Core、Compression、ClientKit、Server 及 App 的常规单元测试均以 Swift Testing 编写。`IMAppLocalAccountE2ETests` 是 UI automation target，Xcode 在该 target 中将 `Testing` 映射为 `_Testing_Unavailable`，不能直接把 `@Test` 与 `XCUIApplication` 用例放在同一 target。其 7 个不启动 App、只验证 HTTPS、TLS、SQLite 和 gateway 行为的用例已迁入 [`IMAppTests/LocalAccountIntegrationTests.swift`](../../IMApp/IMAppTests/LocalAccountIntegrationTests.swift)。本地 E2E 共享 scheme 同时包含 Swift Testing 单元 target 和 XCTest UI target；集成套件仅在该 scheme 的 `IM_LOCAL_ACCOUNT_E2E=1` 环境下启用，普通 App 测试不会依赖本地服务。

仍使用 XCTest 的用例均有 UI 自动化调用：本地账户注册及单侧提示重启恢复直接使用 `XCUIApplication`；房间恢复压力用例的可选 `IM_ROOM_RECOVERY_APP_RECONNECT` 分支使用 `XCUIApplication`、截图附件和前台自动重连验证。其余两个 UI target 同样操作应用窗口。后续若将房间恢复压力用例拆为独立的纯传输测试与 UI 自动重连测试，可再把前者迁到 Swift Testing；目前保留原有联合 E2E 的验收路径。

迁移验证：`xcodebuild build-for-testing -project IMApp/IMApp.xcodeproj -scheme IMAppLocalAccountE2E -configuration Debug -destination 'generic/platform=iOS Simulator' -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO` 通过；普通 `IMApp` scheme 只选择新集成套件时，7 项均按预期跳过且测试命令通过。脚本语法、scheme XML 和差异格式检查通过。本地 HTTPS 服务未启动，因此未运行这 7 项的真实联机 E2E。

合并前复核：`swift test --package-path IMCore --jobs 4 --quiet` 通过（128 项）；`swift test --package-path IMServer --jobs 4 --quiet` 在修复上述 admission 测试后全量通过（各 target 合计 1387 项）。

首轮有效性清理时，Core 128 项及 Server 两组定向测试通过。后续合并前复核见上；ClientKit 与 App 全量测试未运行，也未逐一判定约 2430 个原始 `@Test` 的语义价值。

## 2026-12 第二轮：数量增长后的成本治理

第二轮（2026-12-05）沿用上面的判定标准，目标从“找出无意义断言”调整为“在不减少独立故障信号的前提下降低数量与运行成本”。2026-09-25 至 2026-12-05，一方 Swift 测试从约 2,430 个增长到 4,904 个（863 个含测试文件，约 20 万行）；同期新增测试文件 720 个。

### 静态筛选

| 信号 | 结果 | 判定 |
| --- | --- | --- |
| 恒真断言（`XCTAssertTrue(true)` 等） | 0 | 没有可批量删除的恒真测试 |
| 函数体内无直接断言 | 85 | 抽样均为 `exercise(...)`/`verify...` 包装器，断言在共享场景内，不是空白测试 |
| 只断言测试替身调用 | 1 | 保留：验证重试桶的实际输入顺序 |
| 规范化后完全相同的函数体 | 7 组 | 3 组本轮合并；4 组经阅读确认保留：2 组用不同 DDL 触发不同 readiness 错误（`DROP TABLE` 与 `DISABLE TRIGGER`），2 组校验不同策略 |
| 结构同构（标识符与字面量归一后相同） | 35 条 | 多为同一代码路径的不同弱输入，按首轮标准保留 |
| sleep/轮询 | 548 个调用点 / 263 个测试函数 | 多数是有界重试或有意的时间窗口；无批量替换条件，见下节时序基线 |

结论：当前不存在可以直接批量清除的“无意义测试”堆。可压缩的是**同一失败信号的模板展开**、**单测试文件碎片化**（446 个文件只有 ≤3 个测试，其中 162 个只有 1 个）和**时序成本**。按文件数或测试数设删除指标会删掉弱输入证据。

### 本轮合并

| 结论 | 证据与处理 |
| --- | --- |
| 合并同一失败信号的必填项校验 | [`GatewayRuntimeConfigurationTests`](../../IMServer/Tests/IMServerTests/GatewayRuntimeConfigurationTests.swift) 中 protobuf 深度、连接池上限和用户分片桶三个“删除必填 key → `missing(key)`”测试合并为参数化 `rejectsMissingRequiredKey(key:)`；三个 key 与错误值保持不变。 |
| 合并同一秘密校验模板 | [`AccountRuntimeConfigurationTests`](../../IMServer/Tests/IMServerTests/AccountRuntimeConfigurationTests.swift) 中 edge authorization secret 与 group-invite key 的“缺失 + 31 字节”两个测试合并为参数化 `rejectsInvalidIndependentSecret(key:)`。 |
| 合并同一拒绝路径的会话反馈 | [`ConversationStoreTests`](../../IMApp/IMAppTests/ConversationStoreTests.swift) 的 `messageSendExplainsRateLimitWithoutDiscardingTheDraft` 与 `messageSendKeepsPrivacyDenialReasonOpaque` 只差错误码、文案和草稿；合并为参数化 `messageSendKeepsDraftAndExplainsFeedback`，保留 rate-limit 与 privacy 两条拒绝路径。 |
| 保留同构但语义独立的 mapper 套件 | Directory/Receipt/Recovery 三个 mapper 套件共享 `fullFields/invalid/failures` 形状，但分别覆盖不同 wire 类型与领域错误，不按结构相似删除。 |

| 删除无法观测当前实现的布局测试 | `firstImageTimelineAndLaterSafeAreaLayoutKeepTheWholeLastRowVisible` 用 `UICollectionView` 内省查找会话列表；当前 [`ChatTimelineScroll`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/ChatTimelineScroll.swift) 使用 SwiftUI `ScrollView` + `LazyVStack`，应用中不存在 `UICollectionView`，查找必然失败，测试既不能通过也不能发现目标故障。删除 57 行；原意“最后一行不被输入框遮挡”需要 UI 自动化覆盖，列为后续项。 |
| 删除同一失效内省的发送确认测试 | [`OutboxConversationSenderTests`](../../IMApp/IMAppTests/OutboxConversationSenderTests.swift) 的 `confirmedTextRemainsInVisibleCell` 用 `UICollectionView.cellForItem(at:)` 判断消息是否仍在同一可见单元格；当前时间线同样是 SwiftUI `ScrollView` + `LazyVStack`，两个参数用例都在 5 秒等待后失败。删除 83 行；原意“发送确认后文本不换 cell”需要 UI 自动化覆盖。 |

本轮净减 6 个测试函数、约 178 行；没有删除任何错误码、配置 key 或用户可见文案的断言。本轮结束后一方测试 4,898 个。

### 验证

- `swift build --package-path IMServer --disable-sandbox --target IMServerTests` 通过（增量构建 44 秒）。
- `swift test --package-path IMServer --disable-sandbox --skip-build --filter 'GatewayRuntimeConfigurationTests|AccountRuntimeConfigurationTests'`：52 项通过（合并前 55 项）。
- `IMAPP_UNIT_TEST_DESTINATION='platform=iOS Simulator,id=3507A2F7-AD94-49DC-99F0-FDE004546621' bash IMApp/Scripts/verify_unit_tests.sh IMAppTests/ConversationStoreTests`：**150 项通过**。删除前同一套件 152 项；该布局测试在修改前后的文件上都以同样方式失败，诊断显示应用视图中不存在 `UICollectionView`。
- `xcrun --toolchain XcodeDefault swift test --package-path IMClientKit --disable-sandbox --skip-build --no-parallel`：1,564 项 / 238 个 suite 通过，墙钟 295.5 秒。

### 时序基线

- ClientKit 全量：1,564 项 / 238 个 suite / 295.5 秒；最慢 suite “client sync” 122.3 秒（占 41%），其后为 19.6 秒和 18.0 秒。
- 548 个 sleep/轮询调用点主要分三类：有界重试（`for _ in 0..<50` + 100 毫秒，等真实后端或投影推进）、有意的时间窗口（120 毫秒跨过 32 毫秒合并窗口、5.05 秒跨过 5 秒年龄上限）、取消占位（`Task.sleep(for: .seconds(60/3600))` 验证取消与 deadline）。
- 因此不能按“含 sleep 即删除”治理：要消除固定等待，需要给生产 repository/coordinator 注入可控时钟，这属于功能接口改造，不是测试清理。本轮只删除因观察对象消失而永久失败的布局测试。

### 下一批

1. **UI 布局证据**：为“最后一行不被输入框遮挡”补一个 XCUITest，用真实可见状态替代已删除的 `UICollectionView` 内省。
2. **时序可测性**：评估为 TTL/合并窗口注入 clock 的收益，只在确实能删除固定等待时改造生产接口。
3. **数据库集成**：schema readiness 的“同体”测试实为不同 DDL 与可观察错误，已确认保留；其余 Postgres 套件继续按“入口—故障注入—可观察结果”审阅，不按静态相似删除。
4. **口径**：Vendor 798 个测试不参与根包 `swift test`，统计与治理均排除，不修改 vendor 快照。
5. **CI 归属**：默认 CI 只跑 signed-out UI；本地账户与双安装 E2E 保留为显式环境验收，不计入默认门禁。
