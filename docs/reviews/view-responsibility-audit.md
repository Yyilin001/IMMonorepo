# View 职责核查：纯视图盘点与架构分层复核

本次盘点保留 2026-12-05 的范围和计数。已删除的资源管理页面、设置辅助视图和搜索框链接到各自移除前的源码快照。

核查日期：2026-12-05。范围：`IMApp/IMApp` 下全部 108 个 SwiftUI `View` 声明（含 `private`/嵌套类型）；不含 `ViewModifier`、`UIViewRepresentable` 和 `UIViewControllerRepresentable`。本文先给出严格的纯/非纯盘点（诊断用），再按团队最新 SwiftUI 架构复核合规性。

## 最新架构口径（当前标准）

团队最新架构（`swiftui-architecture` skill）：Feature-first + MV + Observation + Actor Services + Repository + Router（按需）。

- **View**：声明式布局、展示层 `@State`、Binding、焦点、弹窗、手势、滚动、视图范围内任务启动；不直接做网络/持久化业务。
- **Feature Model**：`@MainActor @Observable`，持有页面级展示状态、加载/错误和用户意图，协调异步。
- **Service / Repository**：可复用业务操作与持久化；Repository 接口不依赖 SwiftUI。
- **Router**：跨页面导航和深链接。

按此口径，View 持有 `@State model`、`.task { await model.load() }`、按钮调用 model intent 都是**规范内**的。前文的“纯/非纯”只用于盘点组件边界，不是质量目标。

### 复核结论

71 个“非纯”视图里，约 50 个是合规的 MV 页面；原约 15 个需治理项已全部处理，剩余工作转为结构拆分（Feature-first、Model 与 View 分文件、Router/Container）：

| 类型 | 视图 | 证据 | 处理 |
| --- | --- | --- | --- |
| View 直接租约/解码 | ✅ 全部完成 | 原 `borrowFile()`、`AVPlayer`、QuickLook 和 `favoriteFile` lease 均已移入 Model | 本轮完成 |
| View 直接访问 Service | ✅ `ResourceMediaCell`、`AvatarResourcePicker`、`LocalDirectConversationView` | 原 `service.thumbnail`、`library.service`、`store.service.prepareLocalMessages()` 已移入 model intent | 本轮已完成 |
| 相机/裁剪编排 | ✅ 全部完成 | `ProfileAvatarEditorModel` 负责权限/拍照处理，`ProfileAvatarCropModel` 负责解码/裁剪/保存反馈 | 本轮完成 |
| 异步头像编排 | ✅ 全部完成 | `AuthorizedProfileView` 与 `AuthorizedGroupAvatarView` 均已提取 Model | 本轮完成 |
| 状态重复 | ✅ `FavoriteDetailPage` | 原 `@State item/loaded/failed/attempt` 已收归 `FavoriteDetailPageModel` | 本轮已完成 |
| 复杂展示状态机 | ✅ `GroupAvatarManagementView` | 复核后主体是合规的 store 渲染 + 展示态 + 视图任务；草稿行预览已提取 `GroupAvatarDraftPreviewModel` | 本轮完成 |
| 测试宿主 | 三个 `*UITestView` | fixture/export/cleanup 在 View | 已移到 `UITestSupport/` |



## 初版纯/非纯口径（盘点用）

- **纯视图**：只把输入映射为界面并转发用户事件；不持有 Store/Service/业务模型，不执行异步加载、持久化、网络或生命周期副作用。允许值输入、只读 `Environment`、`@Binding`/`@FocusState` 等纯 UI 状态，以及调用注入的同步/异步闭包。
- **非纯视图**：满足任一条件：持有或创建 Store/Service/业务状态；用 `.task`/`.onAppear`/`onChange` 发起加载、观察或写入；直接调用 Store/Service 方法；在 view 内做相机、文件、租约、缩略图或 fixture 编排。

结论：**纯视图 37 个（34.3%）**，非纯视图 71 个（65.7%）。纯视图集中在行/占位/工具栏等小组件；页面级 View 普遍同时承担状态、异步加载和命令编排。

## 纯视图（37）

| 视图 | 文件 | 形态 |
| --- | --- | --- |
| `AuthorizedAvatarView` | [`AvatarPipeline.swift`](../../IMApp/IMApp/Shared/Avatar/AvatarPipeline.swift) | 纯包装，转交 `AuthorizedProfileView` |
| `AuthorizedProfileNameView` | [`AvatarPipeline.swift`](../../IMApp/IMApp/Shared/Avatar/AvatarPipeline.swift) | 纯包装，转交 `AuthorizedProfileView` |
| `AuthorizedPublicHandleView` | [`AvatarPipeline.swift`](../../IMApp/IMApp/Shared/Avatar/AvatarPipeline.swift) | 纯包装，转交 `AuthorizedProfileView` |
| `ConnectionStatusButton` | [`ConnectionStatusButton.swift`](../../IMApp/IMApp/Shared/UI/ConnectionStatusButton.swift) | 展示快照 + `onResume` 闭包 + 局部 sheet 状态 |
| `ContactRow` | [`ContactRow.swift`](../../IMApp/IMApp/Features/Contacts/ContactRow.swift) | 值输入 + 布局 |
| `GroupAnnouncementBanner` | [`ConversationGroupManagementViews.swift`](../../IMApp/IMApp/Features/Groups/Management/ConversationGroupManagementViews.swift) | 值输入 + 点击闭包 |
| `GroupMemberRemovalConfirmation` | [`ConversationGroupManagementViews.swift`](../../IMApp/IMApp/Features/Groups/Management/ConversationGroupManagementViews.swift) | 局部 pageID + dismiss |
| `ConversationLabelView` | [`ConversationLabel.swift`](../../IMApp/IMApp/Features/Chat/Shared/ConversationLabel.swift) | 枚举 → 文案/头像 |
| `ConversationMediaPlaceholder` | [`ConversationMediaPlaceholders.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/Media/ConversationMediaPlaceholders.swift) | 固定占位 |
| `ConversationImageAvailabilityPlaceholder` | [`ConversationMediaPlaceholders.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/Media/ConversationMediaPlaceholders.swift) | 状态枚举 + 下载闭包 |
| `SafeLinkPreview` | [`SafeLinkPreview.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/SafeLinkPreview.swift) | 值输入 + `Link` |
| `ZoomableConversationImage` | [`ZoomableConversationImage.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/Media/ZoomableConversationImage.swift) | 局部弹层状态（展示的子视图为非纯） |
| `ConversationAccountMenu` | [`ConversationAccountMenu.swift`](../../IMApp/IMApp/Features/Chat/ConversationList/ConversationAccountMenu.swift) | 菜单 + 闭包 |
| `ConversationTimelineActivityRow` | [`ConversationTimelineActivityRow.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/ConversationTimelineActivityRow.swift) | 枚举 → 文案 |
| `RichMessageText` | [`RichMessageText.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/RichMessageText.swift) | 文本 → `AttributedString` |
| `FavoriteStatus` | [`FavoriteMessagesSheet.swift`](../../IMApp/IMApp/Features/Chat/Favorites/FavoriteMessagesSheet.swift) | 值 + 日期格式化 |
| `MessageComposerPanel` | [`MessageComposerBar.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/MessageComposerBar.swift) | 泛型容器 |
| `MessageComposerBar` | [`MessageComposerBar.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/MessageComposerBar.swift) | 发送态 + 闭包 |
| `ComposerTextInput` | [`MessageComposerBar.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/MessageComposerBar.swift) | 仅 `@Binding` |
| `PendingMessageRow` | [`MessageTimelinePresentation.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/MessageTimelinePresentation.swift) | 值 + 闭包（子视图异步） |
| `ConversationEmptyState` | [`NativePresentation.swift`](../../IMApp/IMApp/Shared/UI/NativePresentation.swift) | 文案 + 布局 |
| `UnreadBadge` | [`NativePresentation.swift`](../../IMApp/IMApp/Shared/UI/NativePresentation.swift) | 数值 + `ScaledMetric` |
| `ConversationSummaryRow` | [`NativePresentation.swift`](../../IMApp/IMApp/Shared/UI/NativePresentation.swift) | 行渲染（含 `.now` 展示判断） |
| `SettingsLabel` | [`NativePresentation.swift`](../../IMApp/IMApp/Shared/UI/NativePresentation.swift) | 只读 Environment |
| `AccountHomeView` | [`NativePresentation.swift`](../../IMApp/IMApp/Shared/UI/NativePresentation.swift) | 值 + 闭包 |
| `PrivacyToggleRow` | [`PrivacySettings.swift`](../../IMApp/IMApp/Features/Settings/Privacy/PrivacySettings.swift) | 受控 Toggle + 闭包 |
| `ResourceByteLimitPicker` | [`ResourceByteLimitPicker.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Library/ResourceByteLimitPicker.swift) | 值 + 闭包 + `NavigationLink` |
| `Options` | [`ResourceByteLimitPicker.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Library/ResourceByteLimitPicker.swift) | 值 + 闭包 |
| `ResourceSettingsPage` | [`ResourceStorageView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Storage/ResourceStorageView.swift) | 泛型容器 |
| `ResourceNavigationLabel` | [`ResourceCenterView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Center/ResourceCenterView.swift) | 图标 + 文案 |
| `ResourceDirectoryRow` | [`ResourceLibraryView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Library/ResourceLibraryView.swift) | 值 + 只读 Environment |
| `ResourceMetadataRow` | [`ResourceLibraryView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Library/ResourceLibraryView.swift) | 值 + 只读 Environment |
| `SearchField` | [`SearchField.swift`](https://github.com/Yyilin001/IMMonorepo/blob/ea2babf49062a233d8ee0b0fbe73b22b341b9379/IMApp/IMApp/Shared/UI/SearchField.swift) | `@Binding` + `@FocusState` |
| `SocialPendingStatusView` | [`SocialPendingStatusView.swift`](../../IMApp/IMApp/Features/Contacts/Components/SocialPendingStatusView.swift) | 列表 + 异步闭包转发 |
| `AccountPreferencePendingView` | [`SocialPendingStatusView.swift`](../../IMApp/IMApp/Features/Contacts/Components/SocialPendingStatusView.swift) | 列表 + 异步闭包转发 |
| `SocialProposalList` | [`SocialPendingStatusView.swift`](../../IMApp/IMApp/Features/Contacts/Components/SocialPendingStatusView.swift) | 列表 + 异步闭包转发 |
| `AvatarPlaceholder` | [`VisualStyle.swift`](../../IMApp/IMApp/Shared/UI/VisualStyle.swift) | 尺寸/符号 |

## 非纯视图（71）

按文件分组；每条给出直接的混合职责证据。

### [`AccountSecurityView.swift`](../../IMApp/IMApp/Features/Settings/Security/AccountSecurityView.swift)

| 视图 | 原因 |
| --- | --- |
| `AccountSecurityView` | `@State` 创建 `AccountSecurityStore`；表单校验 + Task 提交 |

### [`AuthorizedGroupAvatarView.swift`](../../IMApp/IMApp/Shared/Avatar/AuthorizedGroupAvatarView.swift)

| 视图 | 原因 |
| --- | --- |
| `AuthorizedGroupAvatarView` | 头像流水线 Environment + 状态 + `.task` 订阅加载 |

### [`AvatarPipeline.swift`](../../IMApp/IMApp/Shared/Avatar/AvatarPipeline.swift)

| 视图 | 原因 |
| --- | --- |
| `AuthorizedProfileView` | 头像流水线 Environment + 状态 + `.task` 订阅加载 |

### [`ChatTimelineScroll.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/ChatTimelineScroll.swift)

| 视图 | 原因 |
| --- | --- |
| `ChatTimelineScroll` | 225 行滚动状态机（model/viewport/position）+ `.task` 校正 |

### Contacts（已按 Feature 拆分）

- [`ContactsView.swift`](../../IMApp/IMApp/Features/Contacts/ContactsView.swift)：`ContactsRootView`
- [`FriendRequestsView.swift`](../../IMApp/IMApp/Features/Contacts/FriendRequestsView.swift)：`FriendRequestsView`
- [`AddFriendView.swift`](../../IMApp/IMApp/Features/Contacts/AddFriendView.swift)：`AddFriendView`

| 视图 | 原因 |
| --- | --- |
| `ContactsRootView` | `@Bindable ContactsStore` + `.task` observe + 提案动作 |
| `FriendRequestsView` | Store + 审批/加载 Task |
| `AddFriendView` | `ContactsStore` 注入；搜索/申请由 view 发起 Task |

### [`ConversationGroupManagementViews.swift`](../../IMApp/IMApp/Features/Groups/Management/ConversationGroupManagementViews.swift)

| 视图 | 原因 |
| --- | --- |
| `GroupAnnouncementSheet` | Store + Task 保存/清空 |
| `GroupPermissionsSheet` | Store + onChange + Task 保存 |
| `GroupReadReceiptsSheet` | Store + `.task` loadReaders |
| `GroupMembersSheet` | Store + 多 Task 加载/移除/确认 |

### Media（已按 Feature 拆分）

- [`ConversationMediaAttachmentRow.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/Media/ConversationMediaAttachmentRow.swift)
- [`LocalMediaImagePreview.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/Media/LocalMediaImagePreview.swift)
- [`LocalMediaPlayerSheet.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/Media/LocalMediaPlayerSheet.swift)
- [`ConversationImageZoomView.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/Media/ConversationImageZoomView.swift)

| 视图 | 原因 |
| --- | --- |
| `ConversationMediaAttachmentRow` | Store + `.task` 预览/恢复缓存 |
| `ConversationOriginalImageView` | `.task` 加载原图 + 重试状态 |
| `LocalMediaImagePreview` | `.task` 租约/解码/缓存 |
| `LocalMediaPlayerSheet` | `AVPlayer` + `.task` 租约/清理 |

### [`ConversationSettingsView.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Settings/ConversationSettingsView.swift)

| 视图 | 原因 |
| --- | --- |
| `ConversationSettingsView` | Store + context + Task 更新会话状态 |

### [`ConversationSnapshotList.swift`](../../IMApp/IMApp/Features/Chat/ConversationList/ConversationSnapshotList.swift)

| 视图 | 原因 |
| --- | --- |
| `ConversationSnapshotList` | Store + `.task` presentation.run + refresh |
| `ConversationSnapshotRow` | Store + Task 滑动/置顶/免打扰 |

### Chat（已按 Feature 拆分）

- [`ConversationListView.swift`](../../IMApp/IMApp/Features/Chat/ConversationList/ConversationListView.swift)：`ConversationListView`
- [`MessageSearchView.swift`](../../IMApp/IMApp/Features/Chat/ConversationList/MessageSearchView.swift)：`MessageSearchView`
- [`ConversationDetailView.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/ConversationDetailView.swift)：`ConversationDetailView`
- [`ChatRoom/Components/`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components)：附件行、消息行/气泡、转发/复制/编辑 Sheet

| 视图 | 原因 |
| --- | --- |
| `ConversationListView` | Store + `.task` observe 投影/请求 + 导航状态 |
| `MessageSearchView` | Store + `.task` observe/搜索/刷新 |
| `ConversationDetailView` | `@State` 创建 Store；661 行 body + 多 `.task`/store 操作 |
| `ConversationAttachmentRow` | ComposerStore + `.task` 预览/移除附件 |
| `ConversationMessageRow` | Store + Task 上报可见/收藏/撤回 |
| `ConversationMessageBubble` | 直接调用 store 的收藏/撤回/置顶/移除 |
| `ForwardMessagesSheet` | Store + Task 转发 |
| `CopyAttachmentsSheet` | Store + `.task` 复制附件 |
| `MessageEditSheet` | Store + Task 编辑并 dismiss |

### [`DeviceRevocationStatusView.swift`](../../IMApp/IMApp/Features/Settings/Devices/DeviceRevocationStatusView.swift)

| 视图 | 原因 |
| --- | --- |
| `DeviceRevocationStatusView` | 自持 retryTask；`onDisappear` 取消；调用注入 retry |

### [`DeviceSessions.swift`](../../IMApp/IMApp/Features/Settings/Devices/DeviceSessions.swift)

| 视图 | 原因 |
| --- | --- |
| `DeviceSessionsView` | Store + `.task` refresh + 撤销 Task |

### [`FavoriteMessagesSheet.swift`](../../IMApp/IMApp/Features/Chat/Favorites/FavoriteMessagesSheet.swift)

| 视图 | 原因 |
| --- | --- |
| `FavoriteMessagesSheet` | Store + `.task` observeFavorites + 删除 |
| `FavoriteDetailPage` | Store + `.task` observeFavorite |
| `FavoriteDetail` | Store + `.task` 文件/删除 |

### [`FriendPickerView.swift`](../../IMApp/IMApp/Features/Contacts/Components/FriendPickerView.swift)

| 视图 | 原因 |
| --- | --- |
| `FriendPickerView` | Store + 搜索 Task + 250ms 防抖 sleep |

### [`GroupAvatarManagementView.swift`](../../IMApp/IMApp/Features/Groups/Avatar/GroupAvatarManagementView.swift)

| 视图 | 原因 |
| --- | --- |
| `GroupAvatarManagementView` | Store + `.task` observe/deadline + 图片处理器 |
| `GroupAvatarDraftRow` | Store.preview Task + Environment 缓存 |

### [`GroupAvatarRecoveryUITestView.swift`](../../IMApp/IMApp/UITestSupport/GroupAvatarRecoveryUITestView.swift)

| 视图 | 原因 |
| --- | --- |
| `GroupAvatarRecoveryUITestView` | 测试宿主，自建 fixture + Task |

### [`GroupCreationSheet.swift`](../../IMApp/IMApp/Features/Groups/Creation/GroupCreationSheet.swift)

| 视图 | 原因 |
| --- | --- |
| `GroupCreationSheet` | Store + Binding + 多 Task（恢复/取消/提交） |

### [`GroupDirectoryView.swift`](../../IMApp/IMApp/Features/Groups/Directory/GroupDirectoryView.swift)

| 视图 | 原因 |
| --- | --- |
| `GroupDirectoryView` | Store + `.task` observe/refresh |

### [`GroupInvitationsUI.swift`](../../IMApp/IMApp/Features/Groups/Invitations/GroupInvitationsUI.swift)

| 视图 | 原因 |
| --- | --- |
| `GroupInvitationManagementSheet` | Store + Task 创建/撤销/审批 |
| `GroupJoinSheet` | Store + `.task` observe + 提交/取消 |

### [`LocalDirectConversationView.swift`](../../IMApp/IMApp/Features/Chat/LocalDirect/LocalDirectConversationView.swift)

| 视图 | 原因 |
| --- | --- |
| `LocalDirectConversationView` | Store 由 `localDirectConversationStore` 工厂注入；`conversations` 动作 + `.task run()` + 滚动状态 |

### [`MediaFileUsageUITestView.swift`](../../IMApp/IMApp/UITestSupport/MediaFileUsageUITestView.swift)

| 视图 | 原因 |
| --- | --- |
| `MediaFileUsageUITestView` | 测试宿主，自建 fixture + export/share |

### [`MessageTimelinePresentation.swift`](../../IMApp/IMApp/Features/Chat/ChatRoom/Components/MessageTimelinePresentation.swift)

| 视图 | 原因 |
| --- | --- |
| `PendingImagePreview` | `.task` 借阅租约/缩略图/释放 |

### [`NameEditorUI.swift`](../../IMApp/IMApp/Features/Profile/Name/NameEditorUI.swift)

| 视图 | 原因 |
| --- | --- |
| `NameEditorView` | Store + Task 保存/确认/丢弃 |

### [`OfflineProjectionPresentation.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Settings/Offline/OfflineProjectionPresentation.swift)

| 视图 | 原因 |
| --- | --- |
| `OfflineRootView` | Presentation + Task 重试/翻页/退出 |
| `OfflineMessagesView` | Presentation + `.task` 加载更早消息 |

### [`PreferenceActivityUI.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Settings/Preferences/PreferenceActivityUI.swift)

| 视图 | 原因 |
| --- | --- |
| `PreferenceActivityView` | Store + `.task` observe + 恢复/丢弃 |

### [`PrivacySettings.swift`](../../IMApp/IMApp/Features/Settings/Privacy/PrivacySettings.swift)

| 视图 | 原因 |
| --- | --- |
| `PrivacySettingsView` | Store + Task 设置项 |
| `UserBlockSettingsSection` | Store + `.task` observe + 解除屏蔽 |
| `PushWakeSettingsSection` | Store + Task 设置/重试 |

### [`ProfileAvatarEditor.swift`](../../IMApp/IMApp/Features/Profile/Avatar/ProfileAvatarEditor.swift)

| 视图 | 原因 |
| --- | --- |
| `ProfileAvatarEditor` | Store + 相机权限 + Task 保存 |
| `ProfileAvatarCropView` | `ProfileAvatarImageProcessor` + Task 裁剪/保存 |

### [`ProfileNicknameEditor.swift`](../../IMApp/IMApp/Features/Profile/Identity/ProfileNicknameEditor.swift)

| 视图 | 原因 |
| --- | --- |
| `ProfileNicknameEditor` | Store + Task 保存 + `@FocusState` |

### [`PublicIdentitySettingsUI.swift`](../../IMApp/IMApp/Features/Profile/Identity/PublicIdentitySettingsUI.swift)

| 视图 | 原因 |
| --- | --- |
| `PublicIdentitySettingsView` | Store + `.task` load + Task 保存 |
| `ProfileAvatarThumbnail` | Store + `.task` 缩略图 |

### [`AvatarResourcePicker.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Library/AvatarResourcePicker.swift)

| 视图 | 原因 |
| --- | --- |
| `AvatarResourcePicker` | `@State` 创建 `ResourceLibraryStore`；`.task` observe + 选择 |

### [`ResourceBusinessOwnersView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Transfer/ResourceBusinessOwnersView.swift)

| 视图 | 原因 |
| --- | --- |
| `ResourceBusinessOwnersView` | `@State` 创建 Store + `.task` observe/open |

### [`ResourceCenterUITestView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/UITestSupport/ResourceCenterUITestView.swift)

| 视图 | 原因 |
| --- | --- |
| `ResourceCenterUITestView` | 测试宿主，自建 fixture |

### [`ResourceDetailView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Detail/ResourceDetailView.swift)

| 视图 | 原因 |
| --- | --- |
| `ResourceDetailView` | `@State` 创建 Store + `.task` observe/execute |

### [`ResourceMediaCell.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Library/ResourceMediaCell.swift)

| 视图 | 原因 |
| --- | --- |
| `ResourceMediaCell` | Service + `.task` 缩略图 |

### [`ResourceProfileIntentView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Detail/ResourceProfileIntentView.swift)

| 视图 | 原因 |
| --- | --- |
| `ResourceProfileIntentView` | Store + `.task` observe/execute |

### [`ResourceSelectionCleanupView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Library/ResourceSelectionCleanupView.swift)

| 视图 | 原因 |
| --- | --- |
| `ResourceSelectionCleanupView` | `@Bindable` Selection + `commitCleanup()` |

### [`ResourceStorageView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Storage/ResourceStorageView.swift)

| 视图 | 原因 |
| --- | --- |
| `ResourceStorageView` | `@State` 创建 Store + `.task` observe/execute |
| `ResourceDownloadSettingsView` | `@State` 创建 Store + `.task` observe |

### [`ResourceTransferView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Transfer/ResourceTransferView.swift)

| 视图 | 原因 |
| --- | --- |
| `ResourceTransferView` | `@State` 创建 Store + 多 `.task` observe/execute |

### Resources（已按 Screen 拆分）

- [`ResourceCenterView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Center/ResourceCenterView.swift)：`ResourceCenterView`
- [`ResourceLibraryView.swift`](https://github.com/Yyilin001/IMMonorepo/blob/06b4605161cf3455b55108d225d864351d17825e/IMApp/IMApp/Features/Resources/Library/ResourceLibraryView.swift)：`ResourceLibraryView`

| 视图 | 原因 |
| --- | --- |
| `ResourceCenterView` | `@State` 创建 storage + `.task` observe |
| `ResourceLibraryView` | `@State` 创建 Store/Selection + 多 `.task` |

### App（已按 Screen 拆分）

- [`RootView.swift`](../../IMApp/IMApp/App/RootView.swift)：`RootView`
- [`SignInView.swift`](../../IMApp/IMApp/App/SignInView.swift)：`SignInView`
- [`SignedInRootView.swift`](../../IMApp/IMApp/App/SignedInRootView.swift)：`SignedInRootView`

| 视图 | 原因 |
| --- | --- |
| `RootView` | Store + `.task` restore/scene |
| `SignInView` | Store + 表单 + Task 认证 |
| `SignedInRootView` | 多个 Store + Task 初始化/登出 |

### [`UserProfileView.swift`](../../IMApp/IMApp/Features/Profile/UserProfileView.swift)

| 视图 | 原因 |
| --- | --- |
| `UserProfileSheet` | Actions Store + Task 提交/重试 |

## 结构性问题

1. **Feature Model 构造位置。** 9 个 View 在 `init` 中从注入的 Service 构造 Feature Model。最新架构的参考实现允许 `View.init` 创建 `@State model`，因此这不是违规；需要关注的是依赖是否为可替换的 Repository/Service 协议，以及组合根是否统一。`ConversationDetailView` 与 `LocalDirectConversationView` 已改为由调用方注入 store。
2. **页面承担观察与加载。** 大量 `.task { await store.observe() }`、`.task { await store.load() }` 和 `.onChange` 写在 View 上；Store 生命周期与 View 绑定，离开页面即取消，跨页面共享和独立测试都更困难。
3. **媒体/文件操作下沉不足。** 8 个 View 直接做租约、缩略图、原图解码或 AVPlayer 生命周期（`ConversationOriginalImageView`、`LocalMediaImagePreview`、`LocalMediaPlayerSheet`、`PendingImagePreview`、`ProfileAvatarThumbnail`、`ResourceMediaCell`、`GroupAvatarDraftRow`、`ProfileAvatarCropView`）。
4. **按钮直接调用 model intent 是允许的。** `Task { await store.xxx() }` 符合“View 触发用户意图”的分工；需要继续关注的是把错误、取消和重试策略留在 Model，而不是散落在 View。
5. **测试宿主 View 含真实服务编排。** `GroupAvatarRecoveryUITestView`、`MediaFileUsageUITestView`、`ResourceCenterUITestView` 在 View 内创建 fixture、导出和清理；本轮已移到 `IMApp/IMApp/UITestSupport/`，与产品 Features 目录分开，仍留在 app target 供 UI 测试启动参数使用。
6. **纯视图比例不高但存在。** `NativePresentation`、`MessageComposerBar`、`Resources` 行组件中已有可复用的纯渲染模式；页面层没有按同样方式拆分。

## 本轮已处置

- `ConnectionStatusButton` 从直接持有 `AppStore` 改为接收 `Presentation` 快照 + `onResume` 闭包；视图只保留局部 sheet 状态，已归入纯视图，调用方 `SignedInRootView` 负责从 `AppStore` 生成快照并转发恢复命令。
- `LocalDirectConversationView` 改为接收 `LocalDirectConversationStore`；`ConversationListStore` 新增 `localDirectConversationStore(operationID:service:)` 工厂，两个导航目的地负责构造并注入。
- `ResourceMediaCell` 提取 `ResourceMediaCellModel`：View 只启动 `.task` 和渲染 `model.image`，缩略图 Service 不再出现在 View。
- `AvatarResourcePicker` 的 `library.service.avatarSelection` 收为 `ResourceLibraryStore.avatarSelection(for:)` model intent。
- `LocalDirectConversationView` 的 `store.service.prepareLocalMessages()` 收为 `LocalDirectConversationStore.retryPreparingLocalMessages()`，同时把 store 的 `service` 改为 `private`。
- `LocalMediaImagePreview` 提取 `LocalMediaImagePreviewModel`：租约借还、缩略图解码、取消和失败结果都由 Model 处理，View 只消费 `image` 与 `LoadOutcome`。
- `PendingImagePreview` 提取 `PendingImagePreviewModel`：借阅、缩略图解码、取消与 `remember` 回写都在 Model 内。
- `ConversationAttachmentRow` 提取 `ConversationAttachmentRowModel`：附件预览的租约借还和解码离开 View。
- `LocalMediaPlayerSheet` 提取 `LocalMediaPlayerModel`：`AVPlayer`、播放状态和文件租约由 Model 持有，View 只处理 scenePhase 和渲染。
- `FavoriteDetail` 提取 `FavoriteDetailModel`：附件 lease、QuickLook URL 和读取失败反馈由 Model 持有。
- `FavoriteDetailPage` 提取 `FavoriteDetailPageModel`：loading/loaded/failed 与重试 attempt 收归 Model，View 不再保留四份重复状态。
- `ConversationMediaAttachmentRow` 提取 `ConversationMediaAttachmentRowModel`：文件 QuickLook 的 lease、格式转换、失败反馈和关闭释放由 Model 负责，View 只保留播放器弹层与按钮状态。
- `AuthorizedGroupAvatarView` 提取 `GroupAvatarModel`：pipeline 激活/失效订阅、generation/refresh、TTL 和重试循环由 Model 持有；View 保留可见性、布局与 DEBUG trace。8 项 `GroupAvatarPipelineTests` 通过。
- `AuthorizedProfileView` 提取 `AuthorizedProfileModel`：page scope 借用/释放、activation 失效订阅、generation/refresh、TTL、节流与重试循环由 Model 持有；21 项 `ProfileAvatarPipelineTests` 通过。
- `ProfileAvatarEditor` 提取 `ProfileAvatarEditorModel`：相机权限、拍照处理和失败反馈移出 View；弹层与导航路径仍由 View 持有。
- `ProfileAvatarCropView` 提取 `ProfileAvatarCropModel`：原图解码、裁剪导出、保存中和保存反馈由 Model 持有；裁剪几何仍由 UIKit 控制器负责。
- `GroupAvatarDraftRow` 提取 `GroupAvatarDraftPreviewModel`：草稿缩略图加载与取消状态离开 View；`GroupAvatarManagementView` 复核后保留 store 渲染、展示态和视图任务。
- 3 个测试宿主 View 移到 `IMApp/IMApp/UITestSupport/`；Xcode 文件系统同步组会把它们继续编入 app target。

## 按新架构的优先级

1. **P0 去掉 View 内 IO 与 Service 泄漏**：上表 9 个媒体/文件/Service 视图，改为 Feature Model 提供 `load()`/`borrow()` intent，View 只消费状态。
2. **P1 提取页面 Model**：`AvatarEditorModel`、`AvatarProfileModel`、`FavoriteDetailModel`、`MediaPresentationModel`；取消、旧结果覆盖和租约释放由 Model 负责。
3. **P2 Feature-first 拆分**：Chat、Contacts、Groups、Settings、Profile、Resources 已进入 `Features/<Feature>/<Screen>/`，`Features/` 根目录已无扁平 Swift 文件；App 与 Shared 层已建立。剩余：`AppStore`/`AppRealtimeRuntime` 内部拆分、Resources 内部整理，以及为提取出的 Model 补测试。
4. **P3 AppContainer / AppRouter**：依赖在组合根统一注入；`RootView` 与 `UserProfileView` 里的 destination 注册收敛到 Router。
5. **测试**：为每个提取出的 Model 补状态转换、取消、旧结果覆盖和资源释放测试。

## 方法与限制

本次为静态核查：以 `View` 声明为粒度，读取存储属性、`body`、`.task`/`onAppear`/`onChange`、Store/Service 引用和闭包调用后人工判定。未运行 UI 或快照测试；`@Environment` 只读样式值、`@ScaledMetric`、`@Namespace` 不视为业务状态。`ViewModifier`、Representable 与私有 MessagingUI 包不在本表范围。
