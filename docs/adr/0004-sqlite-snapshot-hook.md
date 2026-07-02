# ADR-0004: Agent SQLite 快照使用 VACUUM INTO 与原子发布

- 状态：已接受
- 日期：2026-11-17
- 决策人：nighthecate

## 背景

数据类动词必须在执行前留下可恢复的 SQLite 快照及 `(size, WAL 帧数)` 对账基线。快照必须先完成 `wal_checkpoint(TRUNCATE)`，生成过程不能交给可替换的 Executor，也不能让 Hub 或 Intent 任意选择宿主机源路径。普通 Agent 与 Executor 使用不同非 root 身份，二者在 quarantine 下的写边界必须分离。

## 决策

1. 使用 rusqlite 自带 SQLite 的 `VACUUM INTO`，不引入另一套 backup API 绑定。checkpoint 的 busy、剩余 WAL 帧数与已 checkpoint 帧数必须全部为零，任一步失败都不生成正式快照、不执行 Intent。
2. 源数据库由 `FOUETTES_AGENT_SQLITE_SOURCES` 的服务名到绝对路径 JSON 映射配置；Intent 只携带注册表注入的 `touches_data`。源文件以读写、no-follow、禁止隐式创建的方式打开。旧 Intent 缺少 `touches_data` 时按 false 解码，新 Hub 总是显式发送。
3. `VACUUM INTO` 写同目录隐藏临时文件。完成后设置 `0600` 并同步，以硬链接原子发布唯一的 `<ULID>.db`，禁止覆盖同名文件，再删除临时名并同步目录。`quarantine/snapshots/` 与服务目录为 `0700` 且归 Agent 管理；Executor 的可写 quarantine 子树与快照树互不重叠。
4. 数据类 before-image 使用确定性 CBOR map 保存 `snapshot_id`、`size` 和 `wal_frames`。快照或捕获失败通过仅限失败的 `received → result(failure)` 边持久化，不伪造 before-image，不进入 Executor，也不形成 uncertain。
5. 磁盘空间经可替换 probe 读取；本决策不设置低水位阈值，retention 策略负责后续拒绝。快照发布后、journal 提交前崩溃可能留下未引用文件，恢复不得复用该文件，后续由 retention 清理。

## 后果

- 正面：复用现有 bundled SQLite，无新增本地库依赖；快照内容包含 checkpoint 前 WAL 中已提交数据；正式路径只出现完整文件，同名快照不会被覆盖；源路径不跨协议边界，Executor 无快照写权限。
- 负面：`VACUUM INTO` 需要额外磁盘空间且耗时随库增长；崩溃产生的未引用快照要等待 retention 清理。低水位阈值未落地前，空间耗尽表现为快照确定失败。
- 运维：部署必须为每个数据服务配置本地源路径，并安装 Agent 所有的 `quarantine/snapshots/`。回滚代码前需保留 Agent journal schema v4 的备份；源码回滚不能替代已迁移数据库的数据回滚。

## 参考

- `docs/fouettes-spec.md` §5.1、§5.4、§6.1
- `docs/adr/0002-executor-sandbox.md`、`docs/adr/0003-builtin-rollback.md`
- SQLite `VACUUM INTO`、`PRAGMA wal_checkpoint(TRUNCATE)` 文档
