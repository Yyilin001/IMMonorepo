# 导航与路由复核：与导航 Skill 对齐

复核日期：2026-12-06。范围：`IMApp/IMApp` 的 `NavigationStack`、`NavigationPath`、`navigationDestination`、`sheet`/`fullScreenCover` 与深链接入口。依据 `swiftui-navigation-presentation` 与 `swiftui-navigation-lifecycle` 两个 Skill 的默认原则与反模式。

## 当前结构

- **Router**：`App/AppRouter.swift` 的 `RootNavigationStore` 持有 `selectedTab`、`path` 和跨 Tab 导航方法。
- **根栈**：`SignedInRootView` 的 `NavigationStack(path:)`，承载会话、联系人、资源路由。
- **局部栈**：`UserProfileSheet` 在独立呈现时创建自己的 `NavigationStack`；各 Sheet 内部使用局部栈。
- **Route**：`ConversationRoute`、`LocalDirectConversationRoute`、`ContactsRoute`、`ResourceRoute`，均为小 `Hashable` 值，不携带 View/closure/大型 model。

## 符合项

| 原则 | 证据 |
| --- | --- |
| Route 是稳定的小值且强类型 | `ConversationRoute.roomID: RoomID`、`messageID: MessageID?`；`LocalDirectConversationRoute.operationID: DirectRoomOperationID`；`ContactsRoute.contact(UserID)`；`ResourceRoute` 使用 `RoomID`/`ResourceKey` |
| 一种 route 一个 destination | 会话与本地直聊的 destination 收敛到 `ConversationNavigation` 共享 modifier |
| Path 变更集中 | `RootNavigationStore.path`、`selectedTab`、`conversationAction` 均为 `private(set)`；业务通过 `push`/`showConversation`/`select`/`request` 变更 |
| 顶层 Router 不膨胀 | `RootNavigationStore` 约 90 行，不持有业务依赖 |
| 视图任务/路径驱动 | 全部 51 个 `NavigationStack` 均使用 `path:` 绑定；业务代码无 `NavigationLink { destination }`；局部路径按用途命名（如 `messageSearchPath`、`membersPath`、`cleanupPath`），不使用 `navigationPath1`；路由值仍为强类型 |
| 模态用互斥状态 | 设置 Sheet 使用 `PresentedSettingsSheet: Identifiable` |

## 仍存在的问题

| 问题 | 证据 | 建议 |
| --- | --- | --- |
| 资源路由生产未挂载 | `resourceDestinations` 只在 `ResourceCenterUITestView` 使用；`SignedInRootView` 只注入 `\.resourceNavigation` | 组合根提供 `ResourceManagementService` 后，在根栈挂载 `resourceDestinations`；否则资源中心在生产不可达 |
| Profile 栈依赖不一致 | 共享 `conversationDestinations` 后，`UserProfileSheet` 仍传 `groupInvitationStore: nil` | 让 `UserInteractionContext` 提供 group invitation store，或由 Router 统一注入 |
| `pathBinding` 仍是写绑定 | `NavigationStack(path:)` 需要写绑定，但业务代码已无直接 `path.append` | 保持 intents 为唯一业务入口；侧滑返回由系统写绑定 |
| 一次性命令通道 | `conversationAction` 已改为 `request`/`consumeConversationAction` | 可评估改为 Router 方法内直接执行动作，彻底消除 `onChange` |

| 深链接在 View 内处理 | `pendingGroupInvitationURL` 的打开逻辑在 `SignedInRootView` | 跨功能深链接归 Router/Coordinator；View 只传 URL |
| 栈状态不恢复 | `NavigationPath` 未持久化 | 若产品要求后台/冷启动恢复栈，补 restoration；当前重启回根页 |
| 功能 Store 边界仍用 String/UUID | `detailStore(for:)` 接收 `route.roomID.rawValue`；本地直聊用 `operationID.uuidValue` | 可在后续把 Store 入口改为强类型 ID，路由层已完成转换 |
| 测试宿主重复 destination | `ResourceCenterUITestView` 仍自建 `ConversationRoute` destination | 可复用 `conversationDestinations`，与产品行为一致 |

## 本轮已修复

- 路由强类型化：`ConversationRoute` 使用 `RoomID`/`MessageID`，`LocalDirectConversationRoute` 使用 `DirectRoomOperationID`，`ContactsRoute.contact` 使用 `UserID`。
- Router 封装：`path`、`selectedTab`、`conversationAction`、`fixtureRoomID` 改为 `private(set)`；新增 `pathBinding`、`tabBinding`、`push`、`popLast`、`select`、`request`、`consumeConversationAction`、`reset`、`setFixtureRoom`。
- 根栈和 Profile 栈共享 `conversationDestinations`，消除重复 destination 与依赖差异。
- 所有业务 `path.append` 改为 Router 方法；离线根页改为 typed `OfflineRoute` 路径；头像编辑改为 typed `ProfileAvatarStep`；会话设置入口统一为 value-based link。
- 资源字节上限选择器拆为 `ResourceByteLimitRow` / `ResourceByteLimitOptions`，由 `ResourceStorageView` 和下载设置页各自注册 typed route。
- 所有模态与 Sheet 内的 `NavigationStack` 增加局部 path 状态（46 处），不再存在非路径绑定的栈。
- 测试同步改为 typed route 与 Router 方法。


## Sheet 收束

同一视图作用域只保留一个 sheet 状态，优先使用 `Identifiable` enum 或单一可选值；多个 Bool/可选 item 互相竞争已消除。

| 视图 | 原状态 | 收束后 |
| --- | --- | --- |
| `ConversationListView` | 新建私聊/群聊、搜索、收藏、偏好，共 4 个 Bool + 1 个 enum | 单个 `PresentedSheet` enum |
| `SignedInRootView` | 设置 Sheet + 群邀请加入 Sheet | 单个 `PresentedSheet`，绑定合并群邀请状态 |
| `ConversationDetailView` | 详情 Sheet + 群能力重申 + 用户资料 | 单个 `PresentedSheet` |
| `GroupMembersSheet` | 生命周期、添加成员、审核移除、用户资料 | 单个 `PresentedSheet` |
| `ResourceStorageView` | 清理预览 + 失效资源保留 | 单个 `PresentedSheet`，绑定在 store 计划间选择 |
| `ConversationMediaAttachmentRow` | 播放器 + QuickLook | 单个 `PresentedSheet` |

嵌套上下文保留自己的 sheet：例如“添加成员”Sheet 内再打开“选择好友”Sheet，以及 Sheet 内容里的独立导航栈。`fullScreenCover`、`sheet` 内容属于新的呈现上下文，不受外层单一 sheet 约束。

仍保留单 sheet 视图的 Bool/item 状态（作用域内只有一个 sheet，不存在竞争）；`alert`、`confirmationDialog` 仍作为独立模态通道，未并入 sheet 状态。


## Alert 收束

同一视图作用域只保留一个 alert 状态。多 alert 的视图已合并为 `Identifiable` enum，标题、按钮和说明都从同一状态派生。

- `GroupMembersSheet`：原“确认退出群聊”Bool + “移出成员”可选成员，合并为单个 `PresentedAlert`；按钮和提示文案按 case 切换。
- `ResourceTransferView`：两个取消确认框合并为单个 `PresentedCancellation`，绑定在 store 的两个互斥计划间选择。
- `ConversationDetailView`：消息移除与置顶确认框合并为单个 `PresentedConfirmation`。
- 其他视图均只有一个 alert 或确认框，保留单 Bool/item 绑定。
- `alert` 与 `confirmationDialog` 仍是不同模态通道，但同一视图的同类状态已收束为一个来源。

## 验证

- `xcodebuild build`（iOS Simulator，generic）通过。
- 全量 IMApp 单元测试：521 通过，0 失败，12 跳过。
- 未做真实侧滑返回、深链接冷启动和状态恢复的运行时验证。
