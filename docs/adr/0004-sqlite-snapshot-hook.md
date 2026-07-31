# ADR-0004: Agent SQLite 快照使用 VACUUM INTO 与原子发布

- 状态：已接受
- 日期：2026-11-17
- 决策人：nighthecate

## 背景

数据类动词必须在执行前留下可恢复的 SQLite 快照及 `(size, WAL 帧数)` 对账基线。快照必须先完成 `wal_checkpoint(TRUNCATE)`，生成过程不能交给可替换的 Executor，也不能让 Hub 或 Intent 任意选择宿主机源路径。普通 Agent 与 Executor 使用不同非 root 身份，二者在 quarantine 下的写边界必须分离。

## 决策

1. 使用 rusqlite 自带 SQLite 的 `VACUUM INTO`，不引入另一套 backup API 绑定。checkpoint 的 busy、剩余 WAL 帧数与已 checkpoint 帧数必须全部为零，任一步失败都不生成正式快照、不执行 Intent。
2. 源数据库由 `FOUETTES_AGENT_SQLITE_SOURCES` 的服务名到绝对路径 JSON 映射配置；Intent 只携带注册表注入的 `touches_data`。源文件以读写、no-follow、禁止隐式创建的方式打开。旧 Intent 缺少 `touches_data` 时按 false 解码，新 Hub 总是显式发送。
3. `VACUUM INTO` 写同目录隐藏临时文件。完成后先以 `wal_checkpoint(PASSIVE)` 复核生成期间没有并发 WAL 写入，再设置 `0600` 并同步，以硬链接原子发布唯一的 `<ULID>.db`，禁止覆盖同名文件，再删除临时名并同步目录。`quarantine/snapshots/` 与服务目录为 `0700` 且归 Agent 管理；Executor 的可写 quarantine 子树与快照树互不重叠。
4. 数据类 before-image 使用确定性 CBOR map 保存 `snapshot_id`、`size` 和 `wal_frames`。快照或捕获失败通过仅限失败的 `received → result(failure)` 边持久化，不伪造 before-image，不进入 Executor，也不形成 uncertain。
5. 数据 adapter 必须把当前 `intent_id` 写入 `_fouettes_write_attribution` 并与数据修改在同一事务提交。成功 result 携带封闭 `data_write_proof`，包含写前/写后 `(size, wal_frames)` 及同一 adapter 连接的写前/写后 `data_version`；两侧均在完整 TRUNCATE checkpoint 后测量。Agent 要求写前状态等于快照基线、写后状态等于自身实测、两个 data version 相等且标记存在；缺一项即缓存失败且不形成成功归因。data version 只用于检测同一连接上的外部提交，不被解释为全局提交计数。数据 Intent 在 `executed` 后中断时，原执行窗口没有可持久恢复的证明，恢复直接形成带原因的 `uncertain`，不得自动重放或补造 clean 归因。
6. 磁盘空间经可替换 probe 读取；quarantine 所在卷可用字节低于集中配置的低水位时，以 `snapshot_low_disk_space` 在 checkpoint、归因表修改与 Executor 调用之前硬拒绝，probe 失败同样不得继续。快照发布后、journal 提交前崩溃可能留下未引用文件，恢复不得复用该文件，后续由 retention 清理。
7. retention 由 Agent 周期任务执行，每服务按规范 ULID 选取最新 3 份，并按 ULID 时间戳应用 7 天 TTL；数量超限与 TTL 过期的删除集合取并集。`before-image`、`executed`、`uncertain` 的引用豁免。goal 完成通知尚未到达 Agent 前，非空 `goal_id` 的引用一律保守豁免，不能从单条 `result` 推断 goal 完结。活动引用解析失败时整轮不删除。
8. 清扫器只处理 `quarantine/snapshots/<svc>/<ULID>.db` 中的普通非符号链接文件，忽略临时文件、非法命名和链接；从 quarantine 根开始逐层以 `O_DIRECTORY | O_NOFOLLOW` 打开目录，枚举与最终 `unlinkat` 共享固定的 snapshots/service 目录描述符，不在删除前重新解析中间路径。删除计划先于任何删除完成，成功与失败均记录不含宿主机路径的结构化日志。
9. 快照回滚在停服或其他服务变更前打开并校验普通非符号链接快照，随后持续持有同一文件描述符直至原子替换完成，不在停服后按路径重开。retention 即使在回滚期间 unlink 该路径，恢复仍读取已打开描述符。

## 后果

- 正面：复用现有 bundled SQLite，无新增本地库依赖；快照内容包含 checkpoint 前 WAL 中已提交数据；正式路径只出现完整文件，同名快照不会被覆盖；源路径不跨协议边界，Executor 无快照写权限。
- 负面：`VACUUM INTO` 需要额外磁盘空间且耗时随库增长；固定低水位不替代按源库大小进行的容量规划。崩溃产生的未引用快照要等待 retention 清理；goal 完成通知接线前，goal 关联快照采取保守保留，不能用 TTL 强行释放仍可能需要回滚的文件。
- 运维：部署必须为每个数据服务配置本地源路径，并安装 Agent 所有的 `quarantine/snapshots/`。低水位与清扫周期分别由 `FOUETTES_AGENT_SNAPSHOT_MIN_FREE_BYTES`、`FOUETTES_AGENT_SNAPSHOT_SWEEP_INTERVAL_MS` 配置。回滚代码前需保留 Agent journal schema v5 的备份；源码回滚不能替代已迁移数据库的数据回滚。

## 参考

- `docs/fouettes-spec.md` §5.1、§5.4、§6.1
- `docs/adr/0002-executor-sandbox.md`、`docs/adr/0003-builtin-rollback.md`
- SQLite `VACUUM INTO`、`PRAGMA wal_checkpoint(TRUNCATE)` 文档
