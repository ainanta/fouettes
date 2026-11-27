# SQLite 示例 Adapter 合同

## 1. 范围与唯一写入口

示例数据服务的目标为 `/svc/db`，本地源固定为 Executor 示例根目录下的 `db.sqlite3`。Agent 的 `FOUETTES_AGENT_SQLITE_SOURCES` 必须把 `db` 映射到同一个绝对路径；Intent 及其参数不得携带宿主机路径。

`db.write` 是唯一业务写动词，参数是封闭 CBOR map：

```text
{"value": text}
```

实现仅执行固定的 `INSERT INTO items(value) VALUES (?)`。不存在通用 SQL、任意表名、任意文件、shell 或命令执行动词。`sample_runtime.py` 的固定原语只供 Executor 调用；绕过 Executor 直接调用、直接改库或其他账外变化均视为人工写入，不能获得成功归因。

## 2. 注册与可逆性

`db.write` 的注册约束为：

- `touches_data = 1`；`snapshot_hook = "sqlite.snapshot"`。
- `inverse = "quarantine-restore"`，由 Agent 编译内置能力执行，Executor 不得实现同名恢复路径。
- `idempotent = 0`：执行后发生中断时进入 `uncertain`，不得自动重放或补造证明。
- `request_schema` 只接受 `value` 字段，缺失或额外字段均拒绝。
- 注册必须经过 reviewer Ed25519 签名、enrollment CA 路径校验、有效期与静态吊销检查；相同注册重复执行是幂等跳过，同名不同定义不得更新。

`svc.deploy / svc.rollback-deploy` 与 `svc.stop / svc.start` 使用互逆注册；`svc.healthy` 是只读 probe，以自身填充不可空的 inverse 字段，Goal 编排不得补偿 probe 本身。

## 3. 快照、事务与归因顺序

1. Agent 在 Executor 调用前检查磁盘水位，准备 `_fouettes_write_attribution`，完整执行 `wal_checkpoint(TRUNCATE)`，再以 `VACUUM INTO` 生成并原子发布快照。
2. before-image 保存 `snapshot_id / size / wal_frames`；快照或镜像失败时不得调用 `db.write`。
3. Adapter 使用同一连接完成写前 checkpoint、读取 `data_version` 与主库大小。
4. 一个 `BEGIN IMMEDIATE` 事务同时写入 `items` 和当前 16 字节 `intent_id` 对应的归因标记；任一步失败均回滚。
5. 提交后在同一连接执行写后 checkpoint 并测量大小与 `data_version`，返回六个字段组成的 `data_write_proof`。
6. Agent 复核写前状态等于快照基线、写后状态等于实测、两个 data version 相等且归因标记存在，然后把写后对账事件和原始 result 同事务落 journal；Intent 成功响应另行携带同一 before-image 的规范 `snapshot_id`，供 Hub 补全持久逆操作模板。

缺少标记或证明、checkpoint 不完整、版本变化、基线或写后实测不匹配均形成确定失败，不得形成成功归因。`data_version` 只检测同一连接观察窗口内的其他连接提交，不是全局提交计数。

## 4. Probe 与周期对账

Probe 必须只读，不得借健康检查执行 checkpoint、清理、建表或其他写入。示例 Web probe 对真实回环监听地址请求 `/healthy`，只有有效 HTTP 200 与成功载荷才通过；进程停止后必须失败。示例 SQLite probe 使用只读连接执行固定 `items` 表查询，表缺失或文件不可读时失败，不接受 SQL 参数。

运行巡检应把只读 probe 与 journal 对账结合：probe 判断服务可用性，对账从指定快照基线开始依次采用同一服务的成功写后事件；失败、不确定或缺少写后测量的调用不进入归因链。账外任何文件变化都按疑似人工写入处理，误报只能阻塞恢复，不能放行覆盖。

## 5. 回滚与人工闸门

数据恢复只能走 `snapshot-replace` 或 `quarantine-restore`。执行前必须完成 journal 对账；发现账外变化时打开人工批准闸门。批准后仍须重新检查源状态并持有 SQLite 写锁，任何并发变化都要求重新批准。Executor、注册脚本和 probe 均不得绕过该路径。

## 6. 部署权限边界

数据库文件及其父目录只允许 Agent、示例 Executor 和受控服务身份所需的最低读写权限；快照树只归 Agent 管理，不进入 Executor 可写 bind。安装时应为源库配置专用共享组与 `0660` 文件权限，父目录不得向其他用户开放写权限。Agent 与 Executor 均以 `umask 0007` 运行，WAL/SHM 附属文件也必须保持同一共享组和组写权限。签名私钥仅由服务端注册命令读取，Hub 验签只加载公开证书与吊销列表；日志、结果和错误消息不得包含密钥材料或受保护配置。
