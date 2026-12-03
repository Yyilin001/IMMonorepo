# 账号通知待办与预留推送接口

更新于 2026-12-01。APNs 可见提醒为预留状态，通知入队代表账号服务已承担投递责任。

## 当前生产组合

```text
房间 Actor 接受事务 → PostgreSQL 提交 → 发送方确认
                       → WAL CDC → 按提交时成员区间投递
  → 账号事务：去重回执 + 个人 room_head + 同步唤醒 + account_notification_outbox
  → 账号通知 Worker：未配置 delivery，只清理 24 小时前的过期项
```

离线账号依然收到可恢复的个人水位。大群连续普通发送按成员修订合并，只为显式提及或 `@所有人`
创建可见通知待办。普通大群文本可在实时通道预算内发送已授权正文，容量不足时转为房间水位。客户端从已授权的房间日志批量补拉缺失正文。源确认丢失时，
目标持久回执防止重复分配个人序号或重新生成已消费通知。通知的成员修订、房间序号
只是来源事实，不能直接作为未来推送或正文读取的授权。

账号日志记录 `room_head` 时，数据库校验同一用户与源事件已有匹配的持久回执。日志用于增量同步和快照物化，回执用于重放及去重。控制类投影继续保存到 `user_projection_effects` 以供控制面的投递路径读取。

账号待办清理一次最多 128 行，跳过活跃租约，积压时持续分批清理。`account_notification_expired`
记录过期计数。普通房间的账号投影和房间水位在同一事务内提交。单活 Room Core 只在投递效果
或大群水位持久化后确认 LSN。大群逐页推进，页内账号投影和续传游标原子提交。日志裁剪
以实际已完成投递的游标为准。流、分页和心跳故障分别见 `room_cdc_stream`、`room_cdc_group_pages`
和 `room_cdc_heartbeat` 的结构化 Worker 日志。

Core 的 CDC 流每批最多持久处理 512 条源事实，开始收集后最多等待 8 ms。账号投影与分页仍用同一个投递连接预算。`im_v2_room_cdc_projection_batches_total` 统计持久化成功和失败批次，`im_v2_room_cdc_projection_seconds_total` 计入借用连接与实际持久化时间。将 `im_v2_room_cdc_projection_durable_facts_total` 的增量与成功批次数比较可查看平均批量。事实计数包含重放和已持久安排分页的记录，需结合房间投递水位与复制槽检查是否追平。

`im_v2_database_loan_observation_*` 用 `source="room_cdc_projection"` 和 `source="room_cdc_paging"` 分别记录流投影和分页的实际连接占用。比较 `gate_queued`、`awaiting_driver`、`between_sql` 和 `sql` 的窗口差分定位等连接或 SQL 等待。SQL 阶段再区分受众查找、分页读取、账号序号准备与加锁、账号日志追加、房间水位推进和事务控制。SQL 用时包含驱动与数据库等待，批次均值用窗口内总耗时差分除以完成次数差分。

## 检查

在相应分片上检查以下计数和最老年龄，不输出消息内容或设备凭据：

```sql
SELECT active, wal_status, restart_lsn, confirmed_flush_lsn, safe_wal_size,
       pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) AS retained_wal_bytes,
       pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn) AS unconfirmed_wal_bytes
FROM pg_replication_slots WHERE slot_name = 'imv2_room_dispatch';

SELECT count(*) AS pending_rooms, now() - min(oldest.created_at) AS oldest_pending_age
FROM im_v2.room_dispatch_progress p
LEFT JOIN LATERAL (
    SELECT f.created_at FROM im_v2.room_dispatch_facts f
    WHERE f.room_id = p.room_id
      AND (f.room_sequence,f.event_id) > (p.delivered_through,p.delivered_event_id)
      AND (f.room_sequence,f.event_id) <= (p.pending_through,p.pending_event_id)
    ORDER BY f.room_sequence,f.event_id LIMIT 1
) oldest ON true
WHERE (p.pending_through,p.pending_event_id) > (p.delivered_through,p.delivered_event_id);

SELECT count(*), min(created_at) FROM im_v2.account_notification_outbox;
SELECT count(*) FROM im_v2.account_notification_outbox WHERE claim_token IS NOT NULL;
```

当前预留模式下，通知待办增长至保留窗口是预期行为；应按实际消息扇出量评估容量。
按压测的每秒 WAL 量和允许的恢复时长设置 `max_slot_wal_keep_size`，观察保留字节数与磁盘余量。
Slot 丢失时，Core 会以一致性快照从已投递游标补齐，再接续新 slot。通知过期清理独立于个人与房间日志。

## 后续接入

实现并注入 `V2AccountNotificationDelivering` 前，必须实现设备计划去重、当前权限及
偏好、已读、设备撤销、端点代次和限流策略。返回 `accepted` 表示下游持久接手任务，
不是终端展示；抛错或返回 retry 会保留任务并退避。取消保留租约供到期恢复，旧租约
不能确认新工作。

现有 `V2APNSPushWakeProvider` 仅发送静默 wake，不能直接用它替代 alert。APNs Key ID、
Team ID、密钥与 endpoint envelope key 沿用配置边界；本轮不要求提供或联网验证。
旧 `mention_wake` 活动不会自动启用可见通知，旧提及意图和 relay 已删除。
