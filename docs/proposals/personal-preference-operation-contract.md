# 会话偏好的弱网合同

置顶、归档与静音共用一个会话修订号。本合同适用于 `V2ConversationStateCommand`。账号收藏使用[独立快照合同](favorite-snapshots.md)。

## 意图与提交

客户端先将目标值写入账户 SQLite 的 `v2_personal_preference_intents`。意图与已冻结操作共用 2,000 条、32 MiB 活跃容量限制。每个房间的队首可以冻结，其他房间独立推进。冻结时，在同一事务内写入领域命令、操作 ID、目标值、预期修订号、首次提交截止时间、指纹与公共工作记录。

预期修订号取已确认原回执和同步投影中的较大值。前项尚未确定时，后项保留为意图。远端并发修改会产生明确的版本冲突。首次提交窗口为入队后七天，未经发送的过期意图可以本地结束，可能已经发送的操作须取得权威结果。公共调度器从 `v2_operation_work` 读取执行状态、轮次预算与重试时间。

## 权威结果

TLS 提交携带预期修订号和首次提交截止时间，返回 `PersonalPreferenceReceipt`。回执绑定账号、房间、操作 ID 与指纹。结果为 committed、rejected 或 closed。成功结果包含实际提交的目标值及新修订号。

`POST /v2/rooms/{roomID}/personal-preferences/operations/recover` 使用 Core Codable 合同。query 可以返回原回执、unresolved 或 fingerprintConflict。closeIfAbsent 须取得同一操作锁，在确认原操作尚未提交后写入关闭记录。超时、取消、403 及普通传输错误均不构成关闭证明。

RoomRef administration 在房间激活期及数据库事务内完成校验、状态更新和不可变回执写入。服务端在同一事务写入用户状态 outbox，由现有 worker 投递用户投影。

## 投影与展示

同步投影需携带正修订号。客户端忽略较旧的修订号，同一修订号携带不同内容会回滚应用事务。三项设置全部关闭时仍保留修订号，以便后续修改继续做版本检查。账号本地分别存放原始回执和同步投影，前者提供后续命令的冻结基线，后者负责页面展示。
