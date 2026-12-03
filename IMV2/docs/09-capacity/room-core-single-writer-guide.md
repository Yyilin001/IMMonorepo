# 单 Room Core 的 Single Writer 设计指导

本文用于评审和验证单 Room Core 内的房间写入调度。部署仍允许多台 Gateway 接入一个 Room Core。Shard Writer 是 Core 进程内的房间状态所有者，按房间 ID 分配职责。具体实现和容量以同条件压测为准。[单活 Room Core 部署](../../../IMV2Server/README.md#单活-room-core-部署)

## Single Writer 的边界

每份可变状态由一个执行主体负责修改，其他执行主体通过命令请求变更。不同房间可以并行，同一房间的发送、权限变更、撤回及其他影响消息顺序的命令共享一条顺序边界。减少线程间反复争用同一份状态，有机会降低同步和缓存一致性开销，收益需要实测。

| 方案 | 所有权与调度 | 需要验证的代价 |
| --- | --- | --- |
| Room Actor | 每个活跃房间拥有独立隔离域，显式队列控制房间内的顺序 | 房间队列、任务唤醒和共享写执行器之间的等待 |
| Shard Writer | 少量 Writer 各自管理一批房间，在同一执行循环中处理多条已就绪命令 | 热点房间隔离、公平调度、归属和停机排空 |

Swift Actor 提供状态隔离。命令 FIFO 由业务队列定义，跨 `await` 的不变量需要显式维护。固定线程或 CPU 亲和性是后续可以独立测量的实现选择。[Swift Actor 的重入语义](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md) · [当前房间执行队列](../../../IMV2Server/Sources/IMV2ActorRuntime/Scheduling/V2RoomTurnLane.swift)

## 借鉴 LMAX Disruptor

Disruptor 是进程内事件传递框架。它将固定容量的环形存储、发布序列、消费者进度和依赖屏障组合起来。可借鉴的机制包括预分配、有界准入、只处理已就绪的一段事件，以及根据负载折中唤醒延迟和 CPU 开销。纯内存事件传递基准用于说明同步开销，IM 吞吐仍以 PostgreSQL 持久化 ACK 及投递覆盖为准。[LMAX Disruptor 官方指南](https://lmax-exchange.github.io/disruptor/user-guide/)

- 每个槽位依次经过申请、写入和发布，消费者只读已发布的事件，槽位在相关消费者处理完成后复用。多生产者需要处理申请顺序和发布完成顺序不一致的情况。
- 首个原型用有界队列、阻塞或异步唤醒，低负载立即处理，高负载批量消费已经就绪的命令。用采样量化队列交接、锁等待和分配成本后，再决定是否实现 Ring Buffer。
- 如需自研 Ring Buffer，先验证 SPSC，再验证 MPSC 的发布和槽位复用。只有出现多个消费者依赖同一事件的需求时，再引入序列屏障。ARM64 与 x86-64 均需验证内存顺序、取消、满队列及关闭退出。

## 原型约束

1. **网络。** 保留 SwiftNIO Gateway 和现有 Gateway 到 Core 的 RPC。网络层处理连接、协议和准入，房间状态变更交给所属 Writer。
2. **业务。** 先试普通文本私聊。同房间每次只推进一个有顺序依赖的轮次。A 房间等待数据库结果时，Writer 可以调度其他已就绪房间。发送快速路径与同房间的权限变更、撤回等操作共同服从房间顺序。
3. **持久化。** 使用共享 PostgreSQL 写连接预算，允许不同房间并行提交和跨房间合批。内存分配的序号可以作为待提交值。提交成功后才推进已提交水位、确认发送和发布投递。沿用数据库的写入围栏、权限版本校验与幂等回执。提交结果未知时，按回执恢复结果后再推进对应房间。[当前写入合同](../../../docs/reviews/message-send-contract.md) · [SQL 追加校验](../../../IMV2Server/Sources/IMV2ServerInfrastructure/PostgresV2RoomWriteDirectBatchAppend.swift)
4. **投递。** 提交后的投递任务消费已提交结果和所需的不可变数据。接收端的网络发送和补拉独立调度，房间写入不等待全部在线接收者完成。

## 验证顺序

先在现有实现中固定接入配额、合批上限和 5 万在线，单独比较 12 与 16 条写连接，记录连接等待、WAL 等待和 ACK 吞吐。再固定同一组数据库和接入配置，比较 Room Actor 与 Shard Writer 原型。使用分散的私聊消息和少数热点房间两种负载，重点观察普通房间是否被热点拖慢。[扇入与反压设计指导](room-core-fan-in-guide.md) · [压测手册](../10-operations/actor-realtime-benchmark.md)

比较指标为服务端 P99 ≤ 100 ms 时的持久化 ACK/s，同时核对确认完整性、拒绝与重试、队列积压、前台游标追平和 Core 重启恢复。只有在相同硬件、负载和持久化语义下得到可重复的提升，才考虑替换现有热路径。
