# 文档入口

仓库文档按当前状态、当前合同和历史证据分开维护。

## 第一层：当前状态（只有三份）

| 想知道 | 看这里 |
| --- | --- |
| 系统由哪些组件组成、消息怎么流动、有哪些不变量 | [当前系统架构](current-system-map.md) |
| 现在有哪些能力、证据到什么等级、协议与 schema 政策 | [当前实现与发布证据](../IM/docs/implementation-status.md) |
| 哪些问题还开着、关闭条件是什么 | [当前问题状态表](reviews/status.md) |

这三份文件是唯一被允许回答"现在是什么样"的地方。它们**不保留时间线**：任何
"最新补充"式的追加都应写进归档目录，而不是追加进状态文档。

## 第二层：当前合同

每个主题的权威设计合同在 [合同索引](reviews/README.md) 里按主题列出。改代码前先在那里
找到对应合同；改完代码要同步更新同一份合同，而不是新写一份。

## 历史记录

已被替代的设计、阶段报告与旧运维步骤从工作树删除，历史可通过 Git 查询。
仍需追溯原测试结论时，正文使用固定提交的链接，不把旧实现和旧容量作为当前合同。

## 其他入口

- [IM 资源系统与 HttpProxyKit 联合改造方案](proposals/resource-system-redesign.md)覆盖客户端媒体处理、共享分段缓存、任务恢复、交互流程与两仓库验收计划。
- [一对一音视频通话与媒体引擎替换方案](proposals/call-media-engine-design.md)涵盖自托管 LiveKit、共享 Swift 边界、替换演练和回滚条件。
- [Mac 原生交叉编译 Linux 服务端](guides/native-linux-release.md)：固定工具链与 glibc SDK、增量缓存、Linux 验证和预编译镜像打包。
- [当前消息发送与结果恢复合同](reviews/message-send-contract.md)：房间顺序、内存权限、原子提交、单份成功记录和只读恢复。
- [消息发送性能记录](reviews/send-throughput-5000-20261008.zh-CN.md)：当前 Actor 链路各轮运行条件、结果及失败边界。

- [服务端解耦验收记录](proposals/server-decoupling-validation.md)：模块边界改造的编译、应用栈与故障验证范围。
- [应用级弱网架构提案](proposals/application-weak-network-design.md)与[实施任务计划](proposals/application-weak-network-implementation-plan.md)：结合当前源码的目标设计；基础组件与个人资料链路已接入，完整差距见[实施状态](proposals/application-weak-network-progress.md)，全量能力尚未验收。
- [会话偏好恢复合同](proposals/personal-preference-operation-contract.md)说明置顶、归档及静音的 RoomRef 回执、队首冻结与投影版本保护。
- [独立收藏快照](proposals/favorite-snapshots.md)说明账号收藏、重复保存、离线重试、附件保留和 schema 96 切换方式。
- [作者资料分发实施计划](proposals/author-presentation-implementation.md)：消息资料补充、共享读取、批量授权和可见订阅的完整完成条件；当前仍在实施。
- [ADR 登记册](../IM/docs/ADR-REGISTER.md)：设计决定与批准状态。
- [开放风险登记表](../IM/docs/10-operations/residual-risk-register.md)：外部发布缺口与关闭条件。
- [验证运行记录索引](reviews/verification-records.md)：每条结论对应的本机运行记录与复现命令。
- [服务端首次验收](verification/server-functional-acceptance-2026-10-22.md)与[问题修复及复验](verification/server-remediation-2026-10-22.md)：保留原始失败证据，分开记录修复后验证与尚未闭环的范围。
- [iOS 应用](../IMApp/README.md)、[网关](../IMServer/README.md)：本机运行与配置说明。

## 提交前

```sh
bash scripts/check_document_links.sh
```

文档链接必须为零断链；该检查已包含在 `scripts/verify.sh` 总门禁中。
