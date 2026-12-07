# 会话列表性能优化方案与设计取舍

- 分支：`feature/conversation-list-optimization`
- 范围：原生 iOS 客户端（`RankedSortedMap`、`IMClientKit`、`IMApp`）
- 状态：已完成全部实现、独立包抽离与真机 120Hz（1w / 5w / 10w）压测验证

---

## 1. 背景与瓶颈诊断

会话列表采用“置顶优先、其次按 `lastActivity` 降序、最后按 `roomID` 升序”的全序规则，同时支持收件箱/归档切换、滚动冻结排序、本地搜索与 120Hz ProMotion 高刷。

优化前，整条更新链路在高频消息到达时存在四处明显瓶颈：

1. **上游 SQLite 全量重读**：`ConversationListStore.observeProjectionChanges()` 忽略了 `ProjectionChangeNotifier.Request` 携带的 `roomIDs`，每次收到 `.conversations` 通知都会全量读取全部会话并分批执行权限、未读数与标题补全。
2. **主线程内存排序与全量物化**：列表状态仅以 `[ConversationListItem]` 存储，单条会话更新需在主线程整体重建数组；打开详情、左滑与私聊去重都需要 $O(n)$ 线性扫描。
3. **快照构建全量拷贝与 $O(n)$ 判等**：`ConversationListSnapshotBuilder.build` 每次刷新都会遍历全部会话重新构造 `[Row]`；`Equatable` 判等在主线程全量比对字典与数组。
4. **整行值快照连带重算外层容器**：即使向下滚动进入 `isOrderFrozen` 冻结态、列表顺序未变，只要屏幕外任意会话收到消息，整份快照变化仍会触发外层 `ScrollView + LazyVStack + ForEach` 每帧重算。

---

## 2. 最终分层架构

```text
GRDB SQLite（持久化 + 按 roomIDs 增量读取）
        │
        ▼
ConversationService / GRDBConversationDataSource（增量补全与权限过滤）
        │
        ▼
ConversationListIndexActor（后台 Actor，持有 RankedIndex = Dictionary + Arena Treap）
        │  ├─ 实体查询：Dictionary O(1)
        │  ├─ 排序与排名：RankedSortedMap（Arena Treap）O(log n)
        │  ├─ 内容与排序分离：orderRevision / membershipVersion / contentRevision
        │  └─ 后台完成 Treap 更新与有序 ID 物化，主线程仅做 O(1) 不可变 collection 替换
        ▼
ConversationListCollection（严格 O(1) 的 RandomAccessCollection + O(1) 版本号判等）
        │
        ▼
ConversationSnapshotPresentation（120Hz CADisplayLink 按帧合并提交）
        │  ├─ displayedStructure（[RoomID] 结构态：冻结或纯内容变更时零刷新）
        │  └─ ConversationRowNodeStore（按需挂载的 ~20 个单行 @Observable 节点，O(v) 精准同步）
        ▼
ConversationSnapshotList（ScrollView + LazyVStack + ForEach(roomIDs) + ConversationObservedRow）
```

### 排序键设计

`ConversationSortKey` 与 SQLite 索引 `ORDER BY is_pinned DESC, last_activity DESC, room_id ASC` 严格一致：

- `isPinned`：`true` 排在 `false` 之前；
- `lastActivity`：时间更新的排在前面；
- `roomID`：作为最终打破平局的唯一键，确保严格全序且稳定不抖动。

---

## 3. 核心设计取舍

### 3.1 独立零依赖包 `RankedSortedMap` 与 Arena 版 Treap

| 维度 | 指针版 `final class Node` | Arena 版 `RankedSortedMap`（采用） |
| --- | --- | --- |
| 内存分配 | 每节点一次堆分配 + ARC 计数 | 连续 `ContiguousArray<Node>` + `Int32` 下标 + `freeList` 复用 |
| CPU Cache | 指针跳转多，Cache Miss 高 | 节点连续排布，局部性好 |
| 并发与值语义 | 引用类型，需额外隔离或深拷贝 | 天然 `struct` 值类型，条件遵守 `Sendable` |
| 全量加载 | 逐条插入 $O(n \log n)$ | 针对 SQLite 已有序结果走单调栈笛卡尔树构建 $O(n)$，乱序自动回退 |

通用数据结构已抽离为独立零依赖 Swift Package `RankedSortedMap`（已推送至私有仓库 `Yyilin001/RankedSortedMap`），拆分两个 Product：
- `RankedSortedMap`（纯 Swift、零依赖，支持 iOS / macOS / Linux）：`RankedSortedMap`、`RankedIndex`、`RankedCollection`、`RankedSnapshotRows`。
- `RankedSortedMapSwiftUI`（可选，iOS 17+ / macOS 14+）：`RankedFrameDriver`、`RankedSnapshotPresentation`。

### 3.2 后台 Actor 化（`ConversationListIndexActor`）

真机压测表明，当规模达到 `50,000` 且以 `1,000/s` 随机微突发（单批 `10 ~ 80` 条，超过原地维护阈值 `≤ 4`）更新时，如果在主线程同步执行 Treap 更新与全量 `orderedValues()` 重建，Debug 下单次耗时会达到 `9.27 ms`，把帧率拖跌至 `16.8 FPS`。

将 `ConversationListIndex` 封装进后台 `actor ConversationListIndexActor` 后：
- 所有 Treap 更新、笛卡尔树重建与 `orderedIDs` 物化全部在后台执行；
- 主线程 `ConversationListStore` 仅做一次 $O(1)$ 不可变 `collection` 引用替换；
- `50,000 @ 1000/s` 真机 Debug 帧率直接从 **`16.8 FPS` 跃升至 `56.2 FPS`**（开启 120Hz + 行级 `@Observable` 后进一步达到 **`119.5 FPS`**）。

### 3.3 为什么采用“结构（`[RoomID]`）+ 按需挂载的单行 `@Observable` 节点”

- **问题**：如果把整行数据打包在不可变结构体快照里喂给 `ForEach`，那么即使向下滚动进入 `isOrderFrozen` 冻结态，屏幕外任意会话的更新仍会引发外层 `ScrollView + LazyVStack + ForEach` 每帧重算。
- **方案**：
  - `ConversationSnapshotList` 的 `ForEach` 仅绑定 `displayedStructure.conversationIDs`（`[String]`），外层配合 `ConversationSnapshotFeeder` 隔离 `store.listRevision` 观察；
  - `ConversationRowNodeStore` 按 `.onAppear` / `.onDisappear` 仅给当前屏幕挂载的可见行维护 `@Observable final class ConversationRowNode`（常驻与屏内可见行数同量级，不预分配 50,000 个对象）；
  - 当处于冻结态（`membershipVersion` 未变）或纯内容变更（`orderRevision` 未变）时，`displayedStructure` **完全不变**（`structRevs = 0`），外层 `LazyVStack` / `ForEach` 零重算，仅通过 $O(v)$ 同步精准刷新屏幕内真正变化的行。

### 3.4 为什么放弃 SwiftUI 窗口分页（`windowStep`）并保留完整 `LazyVStack`

- 实测 `iPhone 18 Pro` 模拟器确认：`List + ForEach` 每次更新严格扫描 $O(n)$（`n + 36` / `n + 84` 次 `subscript`），而 `ScrollView + LazyVStack + ForEach` 实测为 **$O(v)$**（`n = 1,000 ~ 10,000` 时 `subscript` 恒定 62 ～ 100 次）。
- SwiftUI 列表做窗口累加分页会带来滚动条长度跳变、下滑到底部扩容抖动等问题；结合后台 Actor + 单行 `@Observable` 节点后，完整列表在 10 万条规模下已能稳跑 119 FPS，因此直接移除 `windowStep`，保持完整列表体验。

### 3.5 开启 120Hz ProMotion

在 `IMAppInfo.plist` 中开启 `CADisableMinimumFrameDurationOnPhone = true`，并为 `ConversationFrameDriver` 配置 `preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)`，解除 iOS 对 `CADisplayLink` 的 60Hz 封顶。

---

## 4. 实测性能数据

### 4.1 索引层 Release (`-O`) 全场景压测（500 次操作总耗时，T = Arena Treap，A = 有序 Array）

| 规模 `n` | 初始构建 `Build` (T) | 数据增长 `Grow` (T / A) | 尾部跃升 `Promote` (T / A) | 置顶/取消 `Pin/Unpin` (T / A) | 会话删除 `Delete` (T / A) | 混合负载 `Mixed` (T / A) | 首屏切片 `Prefix50` (T) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **100** | `0.09 ms` | `1.67` / `0.10 ms` | `4.64` / `0.17 ms` | `1.96` / `0.08 ms` | `0.08` / `0.00 ms`* | `2.75` / `0.14 ms` | `3.16 ms` |
| **1,000** | `0.44 ms` | `1.86` / `0.21 ms` | `3.81` / `0.41 ms` | `5.45` / `0.28 ms` | `2.49` / `0.18 ms` | `3.76` / `0.20 ms` | `3.34 ms` |
| **10,000** | `3.69 ms` | **`2.16`** / `2.38 ms` | **`3.75`** / `3.85 ms` | `6.12` / `3.17 ms` | `2.48` / `2.28 ms` | `4.67` / `2.37 ms` | `2.92 ms` |
| **50,000** | `16.75 ms` | **`2.56`** / `11.43 ms` | **`3.49`** / `19.86 ms` | **`6.99`** / `16.81 ms` | **`3.87`** / `11.79 ms` | **`5.74`** / `12.84 ms` | `3.47 ms` |
| **100,000** | `32.65 ms` | **`3.39`** / `23.03 ms` | **`5.26`** / `40.33 ms` | **`5.73`** / `34.18 ms` | **`3.72`** / `23.05 ms` | **`5.10`** / `26.44 ms` | `2.83 ms` |

*\*注：`n = 100` 时删除上限为 `50` 条。拐点位于 `n ≈ 10,000`，`100,000` 规模下 Treap 在全部写操作上领先 5 ～ 7.7 倍。*

### 4.2 真机 120Hz ProMotion 极限实测（iPhone 17 Pro Max，Debug `-Onone`，预初始化 2,000 条事件 / 2.00s）

| 场景 | 实际吞吐 | 实测 FPS | P95 帧耗时 | 最大帧耗时 | 掉帧 (>9.5ms / >17.5ms) | 结构重算 (`structRevs`) |
| --- | --- | --- | --- | --- | --- | --- |
| **10,000 顶部实时重排** | **`1,000/s`** | **114.0** | **`8.3 ms`** | `35.7 ms` | `9 / 1` | `47` |
| **10,000 持续滚动冻结** | **`1,000/s`** | **118.5** | **`8.3 ms`** | **`8.3 ms`** | **`0 / 0`** | **`0`** |
| **50,000 顶部实时重排** | **`1,000/s`** | **94.0** | `20.2 ms` | `25.0 ms` | `42 / 10` | `45` |
| **50,000 持续滚动冻结** | **`1,000/s`** | **119.5** | **`8.3 ms`** | `16.2 ms` | **`1 / 0`** | **`0`** |
| **50,000 持续滚动混合（含新增）** | **`995/s`** | **117.9** | **`8.3 ms`** | `16.7 ms` | **`2 / 0`** | `40` |
| **100,000 顶部实时重排** | **`1,000/s`** | **76.0** | `25.0 ms` | `26.7 ms` | `70 / 43` | `44` |
| **100,000 持续滚动冻结** | **`997/s`** | **119.1** | **`8.3 ms`** | `20.1 ms` | **`1 / 1`** | **`0`** |
| **100,000 持续滚动混合（含新增）** | **`995/s`** | **95.5** | `20.2 ms` | `25.0 ms` | `45 / 18` | `19` |

---

## 5. 代码落地与测试索引

### 独立零依赖包（`RankedSortedMap`）
- `RankedSortedMap/Package.swift` & `RankedSortedMap/README.md`
- `RankedSortedMap/Sources/RankedSortedMap/RankedSortedMap.swift`：Arena 版顺序统计 Treap。
- `RankedSortedMap/Sources/RankedSortedMap/RankedIndex.swift`：通用 `RankedIndex` 与 `RankedCollection`。
- `RankedSortedMap/Sources/RankedSortedMap/RankedSnapshotRows.swift`：通用零拷贝快照行集合。
- `RankedSortedMap/Sources/RankedSortedMapSwiftUI/RankedSnapshotPresentation.swift`：通用按帧提交与冻结排序状态机。
- `RankedSortedMap/Tests/RankedSortedMapTests/`：完整单元测试、随机参照对比与多规模压测。

### 客户端集成（`IMClientKit` / `IMApp`）
- `IMClientKit/Package.swift` & `IMClientKit/Sources/IMClientFacade/RankedSortedMapExports.swift`：依赖并导出 `RankedSortedMap`。
- `IMClientKit/Sources/IMClientKit/GRDBLocalSyncStore.swift`：新增 `conversationListEntries(roomIDs:isArchived:)`。
- `IMClientKit/Sources/IMClientFacade/ConversationService.swift`：新增 `conversations(roomIDs:isArchived:)`。
- `IMApp/IMApp/Features/Chat/Shared/ConversationDataSource.swift`：新增 `IncrementalConversationReading` 及 `GRDBConversationDataSource` 实现。
- `IMApp/IMApp/Features/Chat/Shared/ConversationListIndex.swift`：`ConversationSortKey`、`ConversationListCollection`、`ConversationListIndex` 与后台 `ConversationListIndexActor`。
- `IMApp/IMApp/Features/Chat/ConversationList/ConversationListModel.swift`：`ConversationListStore` 增量刷新与后台 Actor 委托。
- `IMApp/IMApp/Features/Chat/ConversationList/ConversationRowNodeStore.swift`：单行 `@Observable` `ConversationRowNode` 与按需挂载节点池。
- `IMApp/IMApp/Features/Chat/Shared/ConversationListSnapshot.swift`：`Rows` 零拷贝存储、`ConversationListStructure`、`ConversationSnapshotPresentation` 与 120Hz `ConversationFrameDriver`。
- `IMApp/IMApp/Features/Chat/ConversationList/ConversationSnapshotList.swift`：`ForEach(roomIDs)` + `ConversationObservedRow` + `ConversationSnapshotFeeder`。
- `IMApp/IMApp/Features/Chat/ConversationList/ConversationListSimulator.swift` & `IMApp/IMApp/App/SignedInRootView.swift`：`#if DEBUG` 左上角多场景多档位随机泊松压测模拟器。
- `IMApp/Config/IMAppInfo.plist`：开启 `CADisableMinimumFrameDurationOnPhone = true`。

### 测试覆盖（全部通过）
- `RankedSortedMapTests`（7/7 通过）
- `IMClientKit/Tests/IMClientKitTests/ConversationFacadeTests.swift`（6/6 通过）
- `IMApp/IMAppTests/ConversationListIndexTests.swift`、`ConversationSnapshotTests.swift`、`ConversationWindowTests.swift`（全部通过）
