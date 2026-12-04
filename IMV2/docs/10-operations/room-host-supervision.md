# 房间服务停机与恢复

当前部署运行一个 Room Core，可以同时运行多个 Gateway。[Core 停机和异常恢复](../../../IMV2Server/README.md#core-停机和异常恢复)说明如何排空写入、确认旧进程退出，以及何时允许新的 Core 启动。

历史容量报告引用的[多 Host 监督手册](https://github.com/Yyilin001/IMMonorepo/blob/0bc61454a498aa6717b056c74e62650d97522a7b/IMV2/docs/10-operations/room-host-supervision.md)记录了旧 Placement 集群的操作。
