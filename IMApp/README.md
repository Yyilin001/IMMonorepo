# IMApp V2

`IMApp` 的运行入口为 V2。当前组合根只注册 V2 登录态、账户 HTTPS 入口、
TLS 会话与本地同步投影。

当前 target 支持 iPhone 与 iPad，最低系统版本为 iOS/iPadOS 18.0。
[场景配置](Config/IMAppInfo.plist)明确关闭多窗口；iPad 声明支持四个方向，
分屏、场景重建及真机系统行为仍须实际验收，不能由 iPhone 模拟器结果替代。
[2026-11-01 iPad 定向证据](../docs/verification/ipad-ui-20261101.json)记录群目录导航、
原生标签/菜单、聊天页标签隐藏与示例发送的三个 UI 用例分批通过；
另有单条竖屏→横屏→设置页→竖屏返回用例，验证草稿保留和输入控件可操作，并保留整屏截图。
这些普通字号、离线示例页面结果不代表完整 iPad 或真机验收。

## 聊天消息滚动

聊天详情使用 iOS 18 的 `ScrollView`、`LazyVStack` 和 `ScrollPosition`。打开会话时显示最新消息，从搜索进入时定位到目标消息。向上翻阅时暂停跟随，滚动停在距顶部 120 pt 以内会请求上一页，也可以点「加载更早消息」。

输入框悬浮在列表底部，消息可以从圆角玻璃后方滚过。输入区通过消息列表自身的 `safeAreaInset(edge: .bottom, spacing: 0)` 插入。系统根据键盘和输入区的实际位置给滚动内容留出空间。列表末尾没有额外占位。停在最新消息时保持底部滚动锚点，只有用户滚动或显式定位消息才切换跟随状态。阅读历史时保留阅读位置，向下拖动列表可以交互式收起键盘。

历史页在拖动或惯性滚动期间到达时，先暂存新插入的部分。滚动结束后，用仍然可见的消息 ID 和实测位置补偿偏移。这样即使本地时间线窗口同时裁掉尾部消息，也能保留阅读位置。正式消息行只渲染一份，保持原有头像、附件和气泡的行为。

## 消息收藏

在已发送的消息上点「收藏」会保存独立快照。重复收藏会增加一份，聊天气泡不显示星标。「我」或会话列表里的收藏入口都能查看快照正文、当时的发送者和来源名称，以及已保存的附件。离线创建先显示「待同步」，无法保存所选版本时会显示失败原因。删除一份收藏不改变其他副本或原消息。

## 当前可运行链路

- SwiftUI V2 根状态机：启动时仅恢复 V2 Keychain 设备凭证。
- 设备专属 Keychain：设备 ID、刷新凭证和本地安装绑定均不进入
  `UserDefaults`。
- 本地 V2 SQLite：只有认证成功后才打开。
- 密码认证：注册或登录会将一次性密码直接交给 HTTPS 账户服务；App
  不持久化密码。
- 设备凭证：账户断言必须绑定本机设备 ID，随后才换取访问/刷新凭证。
- Passkey：底层 ClientKit 仍保留 WebAuthn 构件，但服务端尚未部署完整的
  challenge、验签和凭据生命周期。Passkey 未纳入当前交付范围，因此 App 不声明
  关联域能力，也不展示入口；后续启用时须另行完成服务端认证与真机凭据验收。

认证完成后，App 会打开 V2 本地会话列表，并启动 TLS 网关的同步、心跳和
持久化命令重试。普通私聊通过认证后的精确公开 ID（`@handle`）查询创建；服务端以
幂等操作返回两人唯一房间，客户端和界面不接收或显示内部 `user_id`。发送文本时，客户端先把命令写入本地 outbox，再尝试投递；
网络中断会显示“已安全保存”，恢复连接后重试。会话和消息界面只读取 SQLite
同步投影，不直接读取网络响应。

个人菜单中的“消息接收设置”可关闭非好友消息。该操作与消息发送一样先写入
独立的本地 social outbox；即使离线退出，也会在下次认证、初始同步或后续同步
提示到达后补发。远端同步投影才是多设备之间的最终事实来源。

“联系人”页提供好友列表、收到/发出的申请、按精确公开 ID 添加好友、接受、
拒绝、撤销、删除、屏蔽和从好友资料打开私聊。联系人卡片不使用 UUID：App 只会为
当前 pending/accepted 关系向账户服务批量读取最多 100 条公开资料，并将资料缓存于
本地投影。关系命令先持久化再尝试发送；成功 ACK 只表示命令受理，列表仍等待下一次
用户同步投影确认，离线时则明确显示已安全保存等待重试。

同一页面还提供按精确公开 ID 的“屏蔽/解除屏蔽”。屏蔽命令同样先持久化到
social outbox；目录查询仍不会向用户透露对方是否屏蔽自己。为了让用户能撤销
自己已经建立的屏蔽，服务端只允许重新解析该用户已知的准确公开 ID；若目标反向
屏蔽当前用户，仍与不存在保持相同的不可发现结果。群消息可附带最多 20 个提及
目标：输入 `@all` 或成员公开 ID，客户端在发送前解析成协议级不透明目标并写入
消息 outbox，服务端再根据提交瞬间的成员可见性和角色作最终授权。消息 UI 只展示
“提及人数/所有人”，不展示内部用户 ID。

个人菜单的“后台同步唤醒”默认关闭。用户明确打开后，App 才向系统申请远程通知
注册，并将仅存在内存中的 APNs token 直接提交给已认证的 V2 账户入口；通知本身不
含消息、房间或发送者内容，只会触发现有的同步路径。退出登录会尽力撤销服务端端点，
而该用户的本机偏好会保留，方便下次登录同一账号时重新申请系统 token。

这仍不是发布完成状态：真实设备双端到端回归、Push-enabled App ID /
provisioning profile 与真实 APNs 凭据，以及生产媒体与扫描器的部署验收仍未完成。服务端已有
OSS 与 ClamAV 适配；本地文件系统 provider 和 EICAR 无害扫描夹具限显式测试模式，
用于验证上传、扫描、下载和清理合同，不能替代真实引擎验收。公开身份显示本身
已经可用：私聊列表和详情会使用服务端投影的对端显示名，群成员页只通过已授权、按需的
成员目录显示公开 ID 与显示名，不会把群成员资料扩散为 roster 同步。仍缺的是这条体验在
两台真机离线/重连场景下的端到端及无障碍人工验收。本机双安装回归会通过真实认证命令创建
仅自己的随机群聊、打开并关闭成员页后返回会话列表；普通群聊的成员分页、角色受限
成员增删、@ 提及、1 小时禁言和带审计原因的管理员移除均已接入 V2 的持久化命令与同步
投影。禁言/审计移除与普通成员变更使用各自独立 outbox，网络中断会保留相同操作并在连接
恢复后重放；服务端仍是角色和目标资格的最终授权方。

## 会话状态边界

详情页持有独立的 [在线与输入状态 Store](IMApp/V2/V2ConversationActivityStore.swift) 和
[群消息已读名单 Store](IMApp/V2/V2GroupReadReceiptStore.swift)，视图直接观察各自状态。
前者管理本页订阅消费者、输入租约和远端到期任务；页面观察任务退出时释放自己的共享订阅，
线路订阅仍由 `V2RoomSubscriptionCoordinator` 统一持有，不影响其他订阅消费者。
后者持有分页游标、请求身份和取消中的读取；切换消息或刷新先等待旧读取结束，再启动新请求，
迟到结果不能覆盖新名单，已读成员窗口继续限制在 1,000 人。
群公告、权限恢复、成员目录及管理确认统一由
[群管理 Store](IMApp/V2/V2GroupManagementStore.swift)持有，群页面直接观察同一份权限与成员基线。
群信息读取有独立的代次，时间线刷新不能废弃正在读取的权限；群信息失败只显示群管理反馈，
不把可用的消息时间线标为失败。公告提交后只刷新群信息，不重新读取时间线。
普通消息操作与群置顶共享[在途操作状态](IMApp/V2/V2ConversationMessageActionActivity.swift)，
保持同一消息的互斥边界。持久操作仍由账户服务拥有，页面退出只停止观察。
[输入与发送 Store](IMApp/V2/V2ConversationComposerStore.swift) 独立持有草稿、回复、提及、
附件选择以及发送进度观察。附件草稿通过页面独立任务恢复；发送前恢复草稿后再次检查导入状态，
防止等待期间新开始的导入被跳过。发送权限读取采用独立代次，失败保留已确认限制并显示输入区反馈，
不影响消息时间线。详情页只协调文本提交后的投影刷新；持久发送和文件交接仍由账户服务负责。
[运行组装](IMApp/V2/V2AppRealtimeRuntime.swift)的主体是持有不可变服务引用的组合根，
同文件中的操作适配器和连接覆盖状态各有自己的类型；账户运行任务由 runtime 管理。
连接的策略恢复、消息恢复、覆盖状态、发布设置和设备进度循环由
`V2DefaultClientRuntimeActivity` 统一运行：任一循环失败会取消其余循环并等待收尾，
再把原错误交给连接 runtime；正常结束的取消流也保留取消语义。
[本地同步存储](../IMV2ClientKit/Sources/IMV2ClientKit/GRDBV2LocalSyncStore.swift)保留单个 actor
和权威数据库事务，使投影、同步水位与待确认回执一起提交；命令仓储已按领域分成 actor 扩展，
派生搜索索引使用独立数据库。后续维护按这些所有权与事务边界划分；账户生命周期的完整故障
验收另行记录，文件行数不作为拆分或验收依据。

## 本地开发

单元测试和离线 UI 测试入口为 `Scripts/verify_unit_tests.sh`、`Scripts/verify_ui_tests.sh`。
默认选择已安装的 iPhone 17 模拟器，并使用本地 ad-hoc 签名运行；不固定到某个旧运行时。
Swift Testing 的定向用例标识须包含完整函数签名，例如
`'IMAppTests/V2ConversationStoreTests/clearAnnouncementKeepsRevision()'`；有参数的用例须带参数标签。
单元测试脚本读取结果包确认实际通过数量，零匹配或全部跳过不会报告通过。
默认结果包保留在仓库 `build/test-results/`，也可通过 `IMAPP_UNIT_TEST_RESULT_BUNDLE` 指定新路径。
CI 或指定设备验证应通过 `IMAPP_UNIT_TEST_DESTINATION` / `IMAPP_UI_TEST_DESTINATION`
明确设置 OS 或 UDID。无参数时运行对应 target，传入一个或多个测试标识可只运行受影响用例：

```sh
IMAPP_UNIT_TEST_DESTINATION='platform=iOS Simulator,id=<SIMULATOR_UDID>' \
  bash IMApp/Scripts/verify_unit_tests.sh \
  'IMAppTests/V2ProfileAvatarPipelineTests/oldDecodeDoesNotBorrowRenewal()'
```

客户端直接使用 Xcode 在 macOS 上运行。账户服务、数据库和本地 HTTPS
代理使用隔离 Docker 栈：

```sh
bash IMV2/scripts/run_v2_local_account_stack.sh

# 对本地 HTTPS、账户、私聊投递和运维边界运行黑盒回归
bash IMV2/scripts/verify_v2_local_account_stack.sh
```

该脚本会：

- 创建被 Git 忽略的 `IMV2/.env.local`，其中是仅本机使用的随机密钥；
- 启动 PostgreSQL、仅监听容器回环地址的账户服务、V2 TLS 网关，以及 Nginx；
- 仅向 macOS 发布 `https://localhost:8443`（账户 HTTPS）和
  `localhost:7443`（V2 TLS 网关），不会发布数据库、指标或账户服务的
  内部 HTTP 端口；
- 输出 `IMV2/local-ca/root.crt`。首次使用或从旧代理迁移后，将该证书导入所选模拟器并
  启用完全信任，否则 URLSession 会正确拒绝本地 HTTPS 证书。
- 回归脚本会让两个独立临时账号经 HTTPS 取得设备凭据，并在网关容器内完成真实
  TLS 1.3 / Protobuf 认证：发送端打开私聊并接受一条消息，接收端通过 `SyncPull`
  观察到同一消息。它不会打印或持久化凭据或身份。
- 该回归先验证网关实际提供的 TLS 证书。若本地证书过期，开发脚本使用保留的开发 CA 重新签发证书，再重建 Nginx 和网关加载证书。
- 本地脚本会忽略终端中意外遗留的 `IM_V2_*` 环境变量，始终以受限权限的
  `IMV2/.env.local` 为 Compose 的唯一 V2 配置来源；可用
  `bash IMV2/scripts/test_v2_local_compose_env_precedence.sh` 做无副作用验证。

Debug 默认配置已经是：

```text
IM_V2_ACCOUNT_BASE_URL=https://localhost:8443
IM_V2_GATEWAY_HOST=localhost
IM_V2_GATEWAY_PORT=7443
```

若要在指定模拟器上实际走一次“密码注册 → 设备凭证 → 本地 SQLite 会话”，并验证两份
独立本地账号经 TLS gateway 的私聊投递最终写入接收端 SQLite 投影，显式指定一个 iOS 26.2
或更高版本的模拟器 UDID：

```sh
IMAPP_LOCAL_ACCOUNT_E2E_SIMULATOR_ID='<SIMULATOR_UDID>' \
  bash IMApp/Scripts/verify_local_account_registration_e2e.sh
```

先启动并**手动解锁**该指定模拟器一次；每次模拟器重新启动后都需要重复这个动作，并保持
Mac 已解锁。设备 ID、注册操作和会话凭据使用
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，首次解锁前 iOS 会拒绝 Keychain 访问；
这不是 TLS、Docker 或账户服务故障。若 App 在首次解锁前已启动，解锁后切回前台或点击
“重试”即可重新读取会话，不需要重启 App。脚本会启动或复用本地 Docker 栈，并仅向指定模拟器
导入 `IMV2/local-ca/root.crt`。脚本本身不会抹掉、关闭或重启模拟器；Xcode 的测试运行器
可能在完成后关停其专用目标机，因此请指定可用于测试的模拟器。该回归使用 DEBUG-only 启动参数跳过已有 Keychain
会话恢复，但仍使用实际的 Debug HTTPS/TLS 配置；每次创建一个随机、仅本地使用的
账号。它使用独立的 `IMAppLocalAccountE2E` scheme，因此默认 UI 测试不依赖
Docker 或本地 CA，仍保持离线确定性。与不启动设备的通用编译基线不同，此 E2E
**不能**传入 `CODE_SIGNING_ALLOWED=NO`：模拟器上的设备 ID、注册操作与会话均需要
带应用标识 entitlement 的本地签名，脚本会使用工程的默认 Debug 签名设置。
在部分 iOS 26.2 Simulator/XCTest 组合中，`typeText` 会把 SwiftUI 表单输入截断为首字
符；因此专用 E2E target 仅在 DEBUG 的 `uiTestingLiveLocalAccount` 模式下，通过启动参数
预填随机账号、公开 ID、显示名、一次性的本地测试密码和一次性测试存储域。它仍由 UI 点击
提交，并完整经过真实账户 HTTPS、设备凭证、Keychain 与本地会话；测试结束时会以相同随机
scope 再启动一次 DEBUG-only 清理路径，删除该 scope 的设备凭证、注册操作、安装绑定及对应
SQLite/WAL/SHM 工件。它不会覆盖该模拟器的常规 V2 Keychain 身份、会话或数据库，因此同一台
已解锁模拟器可重复运行。私聊投递检查创建两份随机账号和两条经认证的 TLS 连接；发送端创建
direct room 后双方断线：发送端以自己的 SQLite outbox 保存消息，重新认证后以原幂等 ID 重放；
接收端只以自己的独立 SQLite store 轮询同步并断言最终投影。它不代表两台 App 安装之间的 UI
交互，也不覆盖 APNs 唤醒或任何上线环境。Release
和默认离线 UI 测试均不能使用这些参数。

若需验证**两份独立 App 安装**之间的普通私聊、群聊 UI 投递和离线恢复，明确指定两台已经
启动并手动解锁的不同模拟器：

```sh
IMAPP_LOCAL_TWO_INSTALL_RECEIVER_SIMULATOR_ID='<RECEIVER_SIMULATOR_UDID>' \
IMAPP_LOCAL_TWO_INSTALL_SENDER_SIMULATOR_ID='<SENDER_SIMULATOR_UDID>' \
  IMApp/Scripts/verify_local_account_two_install_e2e.sh
```

若要在最大辅助字体、系统增加对比度和 Arabic RTL 方向下复用同一条本机回归，额外指定：

```sh
IMAPP_LOCAL_TWO_INSTALL_ACCESSIBILITY_PROFILE=accessibility-xl-rtl \
IMAPP_LOCAL_TWO_INSTALL_RECEIVER_SIMULATOR_ID='<RECEIVER_SIMULATOR_UDID>' \
IMAPP_LOCAL_TWO_INSTALL_SENDER_SIMULATOR_ID='<SENDER_SIMULATOR_UDID>' \
  IMApp/Scripts/verify_local_account_two_install_e2e.sh
```

该 profile 不改变随机账号、Keychain/SQLite scope 或投递断言；它会临时将两台指定模拟器设为最大辅助字号和系统增加对比度，并以 RTL 环境启动 App，结束时恢复原有模拟器设置，使已有的真实聊天和设置页裁切、触达区域、语义及对比度审计覆盖该显示配置。

两条本地账户 E2E 在开始前都会检查并仅在过期时续期本地 `rooms-primary/standard` 准入租约；因此长时间未重启的本地 Compose 栈不会因测试专用租约过期而把建群误报为网络失败。此处理只适用于本地开发栈，不替代生产控制面的租约管理。

该独立 scheme 会给两端分别创建随机账号、Keychain/SQLite scope 和安装身份：接收端先通过真实
注册 UI 建立会话并被终止；发送端再通过“新建私聊 → 开始 → 发送”的正常界面路径投递消息；接收端
仅恢复自己的 scope，确认私聊撤回投影后，以发送端公开 ID 创建真实群聊、在按需成员目录确认群主和发送端资料，再通过普通群聊输入区发送带 `@all` 的群消息；接收端会实际
进入后台并重新激活，确认会话详情与 SQLite 消息投影仍在；发送端仅恢复自己的 scope 后确认群与群消息
出现且呈现“提及所有人”，并通过普通输入区回复；最后接收端仅恢复自己的 scope，确认该成员回复也由自身 SQLite 同步投影出现。
在发送端的正常恢复前，脚本还会用仅限 DEBUG 的不可达实时端点启动同一份真实 App：用户经普通私聊输入区发送一条消息后，必须得到“已安全保存，连接恢复后会重试。”的明确反馈。随后以正常端点恢复同一 SQLite scope，接收端最终须在对应私聊详情看到该消息；这同时覆盖离线 outbox 的一次重放与跨投影 UUID 大小写规范化，避免 direct-profile 与 message 投影被错误存为两个房间键。
消息正文以最小 44×44 的可访问容器呈现，编辑和撤回 VoiceOver 操作挂在完整消息行上。它也确认账户菜单只位于会话列表
导航栏，不会遮挡会话详情页的输入和发送按钮。脚本会清理两端本次随机 scope，且不会抹掉、重启或关闭
调用方指定的模拟器。该验证仍仅覆盖本机 Docker 栈和 Simulator，不包含 APNs、真机签名、生产网络或容量。

若用户在设备受保护数据暂不可用时退出登录，App 会持久记录**不含凭据或账号信息**的删除意图，
阻止待删除会话在下次启动时恢复；待设备解锁后切回前台或点击“重试”，才完成 Keychain 凭据删除。

停止本地栈时使用脚本输出的 `docker compose ... down` 命令。数据库卷会被
保留，便于重复运行，但再次启动时必须仍满足当前 schema contract；空白、结构漂移
或含非当前 ledger 的卷会被拒绝，并输出明确的 `down --volumes` 重建命令。主动清空
本地账户数据也使用该命令；不要把它用于任何非本地环境。
本地启动脚本会在开始前、成功构建后以及构建失败退出时，清理带 V2 本地构建阶段
标签且未被引用的 Docker 镜像，以防 classic builder 的临时编译层耗尽 Docker
磁盘；它不会删除已标记镜像、容器或卷，也不会掩盖原始构建失败。

## 发布配置

`Config/IMAppInfo.plist` 从 Xcode build settings 读取：

- `IMV2AccountBaseURL` / `IM_V2_ACCOUNT_BASE_URL`
- `IMV2GatewayHost` / `IM_V2_GATEWAY_HOST`
- `IMV2GatewayPort` / `IM_V2_GATEWAY_PORT`
- `IMV2PushEnvironment` / `IM_V2_PUSH_ENVIRONMENT`

Release 校验要求账户入口为真实 HTTPS 域名（默认 443），且 Push 环境必须为
`production`；占位域名、裸 IP、localhost、
明文 HTTP 和未解析的构建变量都会失败。`Config/IMApp.entitlements` 也会请求
`aps-environment`，因此真实设备签名必须使用启用 Push 的 App ID 和描述文件。自检：

```sh
IMAPP_NETWORK_CONFIG_SELF_TEST=true \
  bash IMApp/Scripts/validate_network_configuration.sh
```

## 验证

```sh
# V2 ClientKit 的编译与测试目标
xcrun --toolchain XcodeDefault swift build --build-tests \
  --package-path IMV2ClientKit --jobs 4

# 不启动模拟器，只构建 App、单元测试与 UI 测试 bundle
bash IMApp/Scripts/verify_generic_simulator_build.sh

# Core + Server + disposable PostgreSQL 的隔离回归
docker compose -f IMV2/docker-compose.isolated-tests.yml \
  run --rm --build swift-tests
```

发布前还必须完成账户服务 HTTPS/限流部署、真实设备端到端回归，以及推送和媒体
链路的部署验收。当前密码与恢复码交付不以启用 Passkey 为前提。完整证据见
[`IMV2/docs/implementation-status.md`](../IMV2/docs/implementation-status.md)；组件
边界与真实投递链路见 [`docs/current-system-map.md`](../docs/current-system-map.md)。

## 无后端界面预览（Debug）

在 Xcode 的 Run → Arguments Passed On Launch 中添加 `-v2-mock-preview`，
即可使用内存中的示例数据浏览实际 SwiftUI 页面。顶部“切换页面”提供会话列表、
聊天详情、联系人、消息接收设置、登录和注册；会话列表还保留新建私聊、建群等正常入口。
此模式跳过生产账户恢复，不打开常规 Keychain/SQLite，不发起真实账户或消息请求。
它用于外观浏览，发送、好友操作和设置保存不代表完整业务流程；头像显示系统占位图。

可加 `-v2-mock-screen messages|chat|contacts|me|privacy|login|register` 指定初始页面。
Release 不包含此入口或夹具。

液态玻璃界面采用系统 Tab Bar、工具栏和 `glassEffect` 输入区；列表和消息内容保持语义背景。
可加 `-v2-mock-hide-controls` 隐藏预览切换栏。Mock 文本发送只更新内存中的消息，重启后恢复示例数据。
