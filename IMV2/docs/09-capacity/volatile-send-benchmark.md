# 隔离 PostgreSQL 消息写入的发送压测

默认在同一台机器启动两个 Gateway、一个独立 Room Core、六个 TLS 压测进程。压测器也可单独部署到指定的 Linux 机器。使用当前私聊 fixture，每一对相邻用户有一个共同的前台房间。50,000 个用户一共使用 25,000 个前台私聊。每条正文为 128 字节。使用原有四种发送频率的人群分布。鉴权和预热完成后才同步起跑。固定到达率来自场景文件。

## 测量范围

1. 每个真实连接发送一次配对私聊并等待回执。账号、房间和权限从独立临时 PostgreSQL 读取。专用二进制仅针对不发生关系或权限变更的 fixture，保留读到的权限事实和模拟提交后的房间游标，供再次激活使用。共同起跑屏障发布后，快照缺失直接失败，禁止回退到这两种准备 SQL。
2. 计时覆盖 TLS 解密后最后一段数据到达、Gateway 解码和准入、Gateway 与 Core 的 RPC、Room Actor 调度、权限检查、序号及回执构造、跨房间合批、回传和 Gateway 的 NIO 写完成。不同进程无须比较单调时钟。另记录压测器按原计划发出到最终收到 ACK 的延迟，包含客户端等待、重试与网络。
3. 16 个实际写连接保留各自的执行器和调度槽，单次收集最多 32 个房间。专用进程在准备好写计划后返回易失结果，该发送不触发 COPY、数据库提交、对应的 WAL、CDC、在线投递、收件端 ACK 或持久幂等证据。后台服务仍可访问临时 PostgreSQL。
4. 服务端四组直方图按响应完成秒归档，汇总使用所有压测进程共同覆盖的完整秒，按消息数合并桶。分段 P99 不可相加。在过载档，成功或延后响应均可能计入服务端直方图，须结合成功 ACK/s、客户端延迟和重试读数判断。
5. 每档核对在线人数、计划量、窗口 ACK 速率、同一批请求最终 ACK 数、重试、丢失、队尾、服务端 P99 和两种准备查询的增量。测量前后查询回执与正文行数、写连接的角色和语句统计，并单列持久回执恢复查询增量。查询不存在的持久回执返回未决，关闭未提交操作不在此压测范围内。零行、零写 SQL 以及零准备查询分别检查。失败档单独保留，不能用瞬时速率替代持续通过的档位。

## 在本机运行

以下命令在仓库根目录执行。需要 Swift 工具链、项目依赖、能创建临时集群的本地 PostgreSQL 16 工具和 pg_stat_statements。请预留足够的文件描述符、可绑定的本地 TCP 端口、磁盘与内存。fixture 和输出均应放在私有临时目录，不能加入版本控制。默认服务构建不含模拟提交逻辑。

```sh
umask 077
RUN=$(mktemp -d)
BIN=$(swift build --package-path IMV2Server -c release --show-bin-path)
for product in IMV2ServerApp IMV2AccountServerApp IMV2GatewayLoadGenerator; do
    swift build --package-path IMV2Server -c release --traits VolatileSendBenchmark --product "$product" || exit 1
done
python3 IMV2/scripts/prepare_v2_actor_realtime_direct_fixture.py \
    --output-dir "$RUN/fixture" --seed 73cce983-8198-4eae-9c25-f2af4c487a72 --users 50000 --foreground-paired
python3 IMV2/scripts/run_v2_actor_realtime_benchmark.py \
    --volatile-send-benchmark --allow-scaled-diagnostic --dedicated-room-core --nodes 2 --loader-partitions 6 \
    --candidate-binary "$BIN/IMV2ServerApp" --candidate-account-binary "$BIN/IMV2AccountServerApp" \
    --loader-binary "$BIN/IMV2GatewayLoadGenerator" --fixture "$RUN/fixture" --output-dir "$RUN/result" \
    --scenario IMV2/load-scenarios/volatile-paired-send-50000.json --measurement-phase rate-3000 \
    --candidate-message-write-connections 16 --candidate-message-write-pipeline-depth 2 \
    --loader-local-port-base 3000 --loader-ramp-per-second 240 --loader-ramp-batch-size 8 \
    --loader-workload-ramp-per-second 240 --timeout-seconds 1500 --server-log-level notice
```

若固定源端口区间已有监听者，用 `--loader-excluded-local-ports` 明确跳过占用的端口。结果在 `candidate/volatile-summary.json`。原始证据包括两个 Gateway 的直方图、六个客户端报告、SQL 计数、在线人数和进程资源采样。测量档名称使用 `rate-` 前缀，最后保留至少 10 秒排空以覆盖末尾 SQL 采样。选择其他速率时保持采样、房间、消息体和成功规则一致。

## 将客户端放在独立压测机

在服务机启动同一个 runner。在上面的命令中加入以下参数，并将原来的 `--loader-binary` 替换为服务机上用于校验的 Linux 压测器文件。服务机无需执行该文件。独立压测机预装的镜像应当只包含同一份 Linux 可执行文件、它的运行库、POSIX shell 和 GNU coreutils。可执行文件放在 `/usr/local/bin/IMV2GatewayLoadGenerator`。runner 使用已有镜像，不会向注册表推送数据。

```sh
--external-loaders "$LOAD_DOCKER_CONTEXT" "$LOAD_IMAGE" "$SERVICE_LAN_IPV4" \
--loader-binary "$LINUX_LOAD_GENERATOR"
```

- Docker context 指向指定的 Linux 测试机。服务机地址须是已配置的私有 IPv4。网络仅需让压测机能访问两个 Gateway 客户端 TLS 端口和两个测试 HTTPS 端口，建议防火墙仅放行压测机。Core RPC、指标、账号上游和本轮临时 PG 保持本机可达。业务数据直接经 TLS 到服务机。用实际主机分配核对物理隔离，Docker context 的名称不能证明分机。
- 六个分区在压测机同一个临时容器中运行，自动分配源端口。确认该机对每个 Gateway 目标的可用源端口足以容纳 25,000 个连接，并核对文件描述符及内存。只传本轮合成凭据分片、公开 CA、场景和起跑文件，不传私钥或数据库。容器以非 root 身份运行，根文件系统只读，工作目录在 tmpfs。证据记录镜像 ID 和二进制 SHA-256。
- 两端使用同步的系统时钟。预检、发布起跑文件前和收集报告后，分别估计压测机相对服务机的时钟偏差区间。区间超出 ±50 ms 或起跑文件送达过晚，整轮不可用于容量结论。原始成功数按压测机的共同窗口计算，单阶段耗时在所属进程测量。服务机的 `docker-control-load-*` 仅代表本机 Docker 客户端，压测器实际 CPU 取压测器的报告。
- 所有分区完成预热后统一起跑。正常结束收回各分区报告，真实 PG 模式使用正常 Release 服务端，并把 `--volatile-send-benchmark` 换为 `--prepared-durable-send --durable-client-audit`。检查 `candidate/external-loaders.json` 的时钟区间和 `cleanupConfirmed`。提前退出或缺分区照实算失败，已完成的报告尽量保留。控制连接中断导致无法确认清理时，按报错中的本轮容器标签检查。容器有自动退出时间。

2026-12-04 用本机服务和同一物理机上的 Linux VM 验证上述流程。两个 Gateway、一个 Core、两个压测分区共建立 24 个 TLS 连接。含预热发出 164 条，收到 164 个 ACK，零重试、队列溢出和遗留积压，两份报告均收回，容器已清理。10 秒低速窗口的目标为 120 条，按窗口计入排程 119 条、收到 ACK 120 条，排程偏差超出 ±0.5%，因此容量判定为失败。此轮仅验证工具连通与计数，不外推 3 万档。

## 3 万与 5 万直压

两个直压场景默认启用 `precomputePairedSends`。六个压测进程在报告 ready 之前，各自按原种子、用户权重和分片排程生成本地发送计划。计划包含目标连接、预解析的房间和发送者、独立的消息 UUID、正文及内容指纹。每个进程最多保存 50 万条，压测正文在进程内共享。包含预热阶段的发送在内，3 万档准备 121.2 万条，5 万档准备 201.2 万条。对照模式将同一场景中的该字段设为 `false`。

开始计时后仍按原 tick 投递。队列满时照常记丢弃，排队后发出的请求保留原计划时间。首次提交时才绑定真实期限并计算操作指纹，后续重试复用它们。协议封包、TLS、心跳、回执解析和超时处理保持真实。报告的 `preparedPlan` 记录准备条数及六个进程的准备 CPU 秒数，`loaderProcessCPUSeconds` 单独记录目标阶段六个进程的合计 CPU 秒数，除以阶段秒数可估算平均占用的 CPU 核数。

复现 3 万档对照时，复制同一场景并仅关闭预生成，各自使用空的输出目录和同一套二进制。每千次网络请求的 CPU 毫秒数按 `1,000,000 × loaderProcessCPUSeconds / (WIRE_SUBMIT + WIRE_RECOVERY_QUERY)` 计算，两个计数取六份客户端报告目标阶段的合计值，包含重试。

```sh
python3 - IMV2/load-scenarios/volatile-paired-send-30000-direct.json "$RUN/control-30000.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    scenario = json.load(f)
scenario["precomputePairedSends"] = False
with open(sys.argv[2], "w") as f:
    json.dump(scenario, f)
PY
```

两档分开启动。每档重新建立并预热 50,000 个连接，先用 1,000 条/秒运行 12 秒，再按目标速率运行 40 秒，最后留 20 秒排空。在上面的命令中分别替换场景为 `IMV2/load-scenarios/volatile-paired-send-30000-direct.json`、`IMV2/load-scenarios/volatile-paired-send-50000-direct.json`，测量阶段为 `rate-30000` 或 `rate-50000`，使用新的输出目录。加入 `--diagnostic-observe-through-failures` 可在过载时继续观察。错误、丢弃、队列溢出和未完成请求仍记为失败。

一次两端之间的 RPC 最多含 32 个不同房间的发送。Gateway 按 Core 认证会话预授予的请求数和字节数发送。部分业务回执只完成原请求。执行容量回到 Core 后，由独立的控制 RPC 批量授予新窗口。等待发送窗口有截止时间，不能每条消息建立一个控制请求。Core 的总容量由所有 Gateway 共享，传输帧、恢复查询和回复缓冲仍独立限量。RPC 线程默认取本服务可用 CPU 数的一半向上取整，范围为 1 到 8，可在生成节点配置时用 `--actor-threads` 显式设置。数据库的跨房间合批参数独立于这些传输设置。

查看吞吐时把计划数、压测器已发送数和成功 ACK 数分开。压测报告保留各分片窗口折算的 ACK/s。运行提前中止时，各分片窗口长度可能不同，应同时查看共同窗口长度和各压测器同一秒区间的计数变化。服务端溢出桶表示超过 1,000 ms；压测器 P99 无有限上界时不要填入某个精确值。起跑时的 5 万在线与测量期间的最低在线分别记录。

## 2026-12-04 直压结果

14 核、48 GiB 的 macOS 主机通过 loopback TLS 同时运行 6 个压测进程、2 个 Gateway 和 1 个 Room Core。以下为相同最终二进制的独立测量。每档先完成 5 万真实连接的登录和预热。

| 目标 msg/s | 窗内连接处理到的排程条数 | 窗口已发 | 窗口成功 ACK | 实际 ACK/s | 服务端 P99 ms | 窗口最低在线 | 客户端队列溢出条数 |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 30,000 | 1,199,919 | 399,439 | 236,924 | 5,922 | >1,000 | 49,874 | 695,461 |
| 50,000 | 1,781,985 | 222,979 | 46,800 | 1,170 | >1,000 | 49,608 | 1,447,717 |

5 万档的目标是 40 秒排程 200 万条，六个调度器均跑完全部 tick。活跃连接的处理器在阶段快照内合计登记 178.2 万条，约 44,542 条/秒。断开的连接和晚于阶段快照才处理的事件均可能造成差额，该数不能单独证明生成数据耗尽了 CPU。两档均出现积压、丢弃和掉线。上表的 ACK/s 表示过载窗口内实际收到的成功回执，无法据此确定满足 P99 100 ms 时的最大吞吐。

| 已回包样本的分段 P99（ms） | 3 万档 | 5 万档 |
|---|---:|---:|
| Gateway 收到最后一段数据到开始处理 | 4 | 116 |
| 开始处理到 Gateway 收到 Core 结果 | >1,000 | >1,000 |
| 拿到结果到 Gateway 完成回包写入 | 30 | 300 |

3 万档有 5.3 秒同时采到了两台 Gateway 的计数器，这一段有 6,186 次批队列已满、2,960 次等待发送额度过期。5 万档连收包和回包也变慢，客户端在该档累计收到 375,665 次 `SERVER_BUSY`（含重试）。实际观测到的压力集中在 Gateway 到 Core 的往返和准入。5 万档缺少连续的 Core 指标采样，无法继续把这一秒以上的耗时精确分摊到 RPC 传输、Actor 排队和执行。下次定位应将压测器移到单独的机器，同时为一次 RPC 记录 Gateway 入队、出队、Core 收到请求和首条回执四个时点。

两个高负载窗口中，消息正文与成功回执落库均为 0，16 个模拟写连接的 SQL 调用为 0，房间初始化、策略查询与持久回执恢复查询的增量也均为 0。客户端已发按逻辑消息计，重试另计。丢弃和未完成消息都计入验收失败。在过载档，服务端 P99 包含返回的延后响应；已丢弃、未回包请求不会提供延迟样本。

优化前 3 万档触发保护而提前结束，全窗 ACK/s 不适合直接比较。按六个压测分片均完整覆盖的第 1 到第 8 秒，原 Gateway 与短批按满额扣费时窗口确认约 8,307 条/秒，同一模拟执行器下改为两端按实际工作量准入后约 19,699 条/秒。最终测量让策略提升任务复用正式写路径的连接执行器，并在模拟提交场景中对持久结果查询返回未决。启动突发的改善不能外推到持续吞吐。

[分阶段脱敏数据](volatile-send-results-2026-12-04.json) 包含各次运行的二进制和场景摘要、分段 P99、采样区间和逐项验收结果。两台 Gateway 与 Core 的部署边界在进程层面真实，物理机、CPU 和内核网络栈为共享资源。

## 发送数据预生成实测

以下三次均先登录 50,000 个真实客户端，使用同一份配对数据、Gateway/Core 二进制及压测器二进制。每个目标窗口 40 秒，六个压测进程与服务同机。3 万档开关各运行一次，5 万档只运行预生成。窗口内正文、持久回执、权限准备和回执恢复查询的数据库访问证据与上次一致。每次热身阶段发出的 12,000 条消息均最终收到成功回执。

| 目标 msg/s | 压测器生成方式 | 窗口首次发出 | 成功 ACK/s | 压测器合计 CPU 秒 | 平均核数 | 每千次网络请求 CPU 毫秒 | 压测器合计 RSS 采样最大值（MiB） |
|---:|---|---:|---:|---:|---:|---:|---:|
| 30,000 | 实时 | 195,292 | 824 | 33.14 | 0.83 | 56.90 | 2,968 |
| 30,000 | 提前 | 344,580 | 4,629 | 38.14 | 0.95 | 49.18 | 3,771 |
| 50,000 | 提前 | 171,372 | 147 | 32.15 | 0.80 | 60.85 | 3,791 |

3 万档提前准备 1,212,000 条，占用 2.41 个 CPU 秒。5 万档提前准备 2,012,000 条，占用 4.92 个 CPU 秒。3 万档的单位网络请求 CPU 成本下降 13.6%，同时机器处理了更多首次发送与重试，窗口总 CPU 时间有所增加。六个压测进程的合计 RSS 采样最大值增加约 803 MiB，每次仅有 3 到 4 个有效快照。三次服务端实际回包样本 P99 均超过 1,000 ms，均出现客户端队列溢出，均未通过容量验收。高负载下每轮的成功、超时与重试比例不同，单次同机对照不能把 ACK 速率的全部变化归因于预生成。

[预生成对照的脱敏数据](paired-send-precompute-results-2026-12-04.json) 包含数据库证据、各阶段 CPU、网络尝试次数、在线人数和验收结果。

## Gateway 到 Core 分段追踪

在预生成直压命令上加入 `--candidate-send-path-trace-mode sampled`，保持 `--server-log-level notice`。结束后运行 `python3 IMV2/scripts/summarize_v2_volatile_rpc.py "$RUN/result/candidate" --same-host`。脚本从阶段报告读取窗口，在各自进程内以单调时钟计时。物理批次与单条 Gateway 请求按进程、操作及入队到返回区间匹配。未匹配和重复匹配单列。样本数及百分位按阶段分别统计，不相加。仅在 Gateway 和 Core 运行于同一物理机时加 `--same-host`，以估算两端间的耗时。

[3 万档定位、优化取舍与 5 万档复测](prepared-gateway-core-traces-2026-12-04.md)。

### Linux Core 的 CPU 栈如何和延迟对齐

当同一条消息的大部分耗时出现在进入 Actor 或调用者恢复时，可在**独占的压测环境**从统一直压起点短时读取 Core 的用户态 CPU 样本。先用本轮进程清单确认 `room-core` 的 PID。采样器与进程使用不同 PID 命名空间时先转换 PID。示例使用 49 Hz 和 7 秒。

```sh
perf record -e cpu-clock:u -F 49 --call-graph fp -p "$CORE_PID" -o core-cpu.perf -- sleep 7
perf report --stdio --no-children --call-graph none -i core-cpu.perf
perf script -i core-cpu.perf
```

用与被测进程完全一致的二进制和共享库解析符号。宿主采容器进程时可以用 `--symfs` 指向容器根目录。记录采样实际起止、丢样、总样本数，以及锁慢路径的直接调用者。CPU 栈只统计线程正在 CPU 上运行的时刻。Actor 切换和恢复耗时要与同操作的单调时钟比较，同时记录主机空闲 CPU 与压力。低频采样仍可能扰动结果，容量结论继续使用成功 ACK、完整直压时间和成功样本覆盖率。[实测示例](gateway-core-window-2026-12-04.md#linux-core-的-cpu-采样)

## 固定 Core 压测的房间工作集与 SQL 证据

Linux 上可用同一入口和场景。指定本机 PostgreSQL 16 的 `--pg-bin-directory`，以能创建临时数据库集群的普通用户运行，并将该目录加入 PATH 供 `psql` 使用。Gateway、Core、压测器与自建 PG 的网络路径和 CPU 配额要随结果记录。在同一 Linux 虚拟机内运行所有进程仍共享 CPU 和内核。

预生成直压通过启动屏障向全部压测器发送相同的计时起止点。`volatile-summary.json` 中目标阶段的 `fixedWindow.acknowledged` 与 `fixedWindow.ackPerSecond` 是完整计划时段内的成功 ACK 数及速率，分区计数缺失或边界不匹配时值为空。旧字段 `ackPerSecond` 为各分区按各自阶段时长计算的速率之和。提前结束时另查 `complete`、实际发起量、溢出、成功延迟样本覆盖和分区在线数。

运行预生成私聊用例时可指定 `--volatile-active-rooms 500`、`5000` 或 `25000`。压测器只从夹具中已有的成对私聊挑选，两个真实成员都可发送。其他连接照常登录和心跳。运行目录内的 `working-set.json` 单独记录初始在线、可发件人数和房间数。Core 驻留名额用 `--maximum-rooms-per-host` 独立配置，基准默认 62,500。

严格隔离构建在预热屏障后拒绝需要首次读取房间归属的请求。由此发生的拒绝按 Core 和 Gateway 记录，不能填充成功 ACK。PostgreSQL 的 SQL 计数经独立采样任务读取，本机自建数据库时走单独的 Unix 套接字。业务 RPC 保留 TCP。对照报告需要同时出示消息正文、永久回执、写角色语句以及策略、房间状态、归属和回执查询的证据。

`serverMs.successfulOriginalSendToAck` 只包含原始发送获得成功回执且 Gateway 已完成回写的样本。`serverMs.chunkToAck` 还包含已进入并发处理的延后、恢复及其他回应。二者都不代替客户端排程到成功 ACK 的分位数，成功样本不足或中途掉线时不能发布为容量结果。[固定 Core 前置链路实测](fixed-core-front-path-2026-12-04.md)

## 使用同一发送计划核对真实 PostgreSQL

`run_v2_actor_realtime_benchmark.py --prepared-durable-send --allow-scaled-diagnostic` 使用与隔离版相同的压测器、配对房间、预生成命令和计时屏障。沿用前述两个 Gateway、一个独立 Core 的参数，用此选项替换 `--volatile-send-benchmark`。分别保存二进制，Gateway、Core 和账号服务使用不含 `VolatileSendBenchmark` 的正常 Release 构建，预生成压测器使用含此 trait 的独立副本。不要设置 `IMV2_BENCHMARK_ONLY`。该测试仅在独立临时数据库中运行。

此模式保留提交后的 CDC，关闭收件端订阅和拉取以隔离发送。输出 `durable-send-facts.json` 为同一数据库快照中正文、唯一操作键、匹配的永久成功回执和序号计数，`room-cdc-drain-proof.json` 单列源房间、落后房间及逻辑复制槽。两次快照的观测时刻不同。预热也写入数据库，要将数据库总数与含预热的整个运行区分。库内正文与回执能逐键核对，默认只采集聚合 ACK。此模式始终标作诊断。

需要解释数据库提交与客户端成功数的差额时，加 `--durable-client-audit`。此选项启用压测器已有的有界操作明细，覆盖预热、直压和排空。每个分区按最多 50 万条预生成命令，加上按连接数和目标数计算的房间预热预留设置上限。明细在负载结束后写入私有输出目录。它会增加逐操作记账成本，比较 CPU 或吞吐时要保持采集选项一致。

服务端和压测器停止后，`durable-client-audit.json` 给出同一数据库快照下的双向核对。客户端已确认的每个键需匹配正文和永久回执的消息 ID、房间序号。数据库中已提交但缺客户端结果、客户端已报告失败或客户端结果未知的数量分别可查。缺分区、重复键、条数不符都不能通过。通过仅证明本次发送端的逐键对账，收件端投递和持续容量需另验。未开启此选项的历史测量无法追补逐操作结论。
