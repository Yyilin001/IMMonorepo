# 单库用户存储配置

Core、Gateway、Account、Admin 和 Operator 使用同一个 PostgreSQL 数据库和 `im_v2` Schema。业务进程使用同一个用户存储 ID，配置文件通过 `IM_V2_USER_SHARD_STORES_JSON` 指定连接，Gateway 的 `IM_V2_USER_SHARD_BUCKET` 与该记录的 ID 一致。

用户状态与投影写入配置中的单库。用户路由来自部署配置。部署、扩容接入节点及恢复说明见[单活 Room Core 部署](../../../IMV2Server/README.md#单活-room-core-部署)。
