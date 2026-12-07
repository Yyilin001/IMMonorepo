# RankedSortedMap

零依赖、纯 Swift 的顺序统计有序映射与内存索引包，同时提供可选的 SwiftUI 按帧提交与冻结排序状态机。

## 模块结构

### 1. `RankedSortedMap`（纯 Swift、零依赖，支持 iOS / macOS / Linux）
- `RankedSortedMap<Key: Comparable, Value>`：基于数组池（Arena）的顺序统计 Treap（Order Statistic Treap），值语义且条件遵守 `Sendable`。
  - 期望 $O(\log n)$：`insert`、`removeValue`、`value(forKey:)`、`rank(of:)`、`element(at:)`
  - $O(\log n + k)$：`prefix(_:)`、`slice(offset:limit:)`
  - $O(n)$：`rebuild(fromSorted:)`（单调栈构建笛卡尔树，乱序时自动安全回退）
- `RankedIndex<ID, SortKey, Element>`：`Dictionary + RankedSortedMap` 组合内存索引，实现内容更新与排序更新分离、增量 `Delta`、`membershipVersion` 追踪与少量重排原地维护有序 ID 缓存。
- `RankedCollection<ID, Element>`：严格满足 `RandomAccessCollection` 的 $O(1)$ 契约的不可变有序集合，支持有界窗口视图（`totalCount` / `hasMore`）。
- `RankedSnapshotRows<ID, Element>`：严格 $O(1)$ 的零拷贝快照行集合（`.direct` 直通、`.frozen` 按 `membershipVersion` $O(1)$ 复用冻结顺序与增删收敛、`.materialized` 过滤回退）。

### 2. `RankedSortedMapSwiftUI`（可选，iOS 17+ / macOS 14+）
- `RankedFrameDriver`：基于 `CADisplayLink`（iOS）的按帧合并提交驱动器，支持 `automatic: false` 用于确定性单元测试。
- `RankedSnapshotPresentation<Key, ID, Element>`：`@MainActor @Observable` 通用列表快照状态机，使用 `AsyncStream(bufferingPolicy: .bufferingNewest(1))` 合并高频输入，内置滚动冻结排序与后台过滤。

## 运行测试

```bash
swift test
swift test -c release --filter benchmarkArenaTreapVsSortedArray
```
