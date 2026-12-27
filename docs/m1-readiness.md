# M1 扩展点启用清单

本文只登记脚手架与后续启用条件。当前所有挂点均未实现对应能力；不得通过 feature、配置或直接调用绕过 M0 拒绝与强制沙箱。

## M1 起始基线

M1 以 `v0.1.0-m0` 为起始基线。M0 范围、验证证据与已知限制固定在 `CHANGELOG.md` 和 `docs/spec-compliance.md`；本文只维护后续能力开关，不复制发布记录。每个能力先完成下方前提与测试，再移除对应拒绝或脚手架，不以配置开关提前启用。

## Manifest 拒绝表切换点

每个标记对应 `hub/src/goal/m0_rejection.gleam` 中恰好一行。启用能力时先完成前置条件，再删除对应拒绝行；Manifest v2 schema 保持不变。

<!-- m1-switch: strategy.canary -->
### `strategy.canary`

- 字段路径：`strategy.canary`
- 错误码：`reserved_strategy_canary`
- 错误消息：`strategy.canary is reserved until M1`
- 绑定能力：`multi-node saga orchestration`
- 能力前提：`durable saga state, multi-node planning, compensation, recovery, and exactly-once intent settlement are implemented`
- 代码改动点：实现并验收多节点 saga 编排后删除对应拒绝行；接入 `saga_states` 的权威读写、崩溃恢复与补偿路径，不修改 Manifest schema。
- 测试解锁点：解锁多节点分批派发、崩溃恢复、逆序补偿、fencing 与恰好一次结算测试；移除未实现断言并保留 M0 单节点回归。

<!-- m1-switch: delivery.queue -->
### `delivery.queue`

- 字段路径：`delivery.queue`
- 错误码：`reserved_delivery_queue`
- 错误消息：`delivery.queue is reserved until M1; only immediate is available in M0`
- 绑定能力：`offline node queue and intent delivery`
- 能力前提：`durable offline queue, TTL expiry, target-lock queueing, retry, and fenced intent delivery are implemented`
- 代码改动点：实现离线队列与 intent 投递后删除对应拒绝行；接入持久队列、TTL、目标锁排队和重连投递，不修改 Manifest schema。
- 测试解锁点：解锁离线恢复、TTL 边界、锁冲突排队、重复投递去重、过期 fencing 与断链三禁止测试。

<!-- m1-switch: abort.probe-fail-rate -->
### `abort.probe-fail-rate`

- 字段路径：`abort.probe-fail-rate`
- 错误码：`reserved_abort_probe_fail_rate`
- 错误消息：`abort.probe-fail-rate percentages are reserved until M1; M0 aborts on any probe failure`
- 绑定能力：`canary-batch probe failure-rate aborts`
- 能力前提：`canary batches and per-batch probe accounting define and test the percentage trigger`
- 代码改动点：canary 批次及逐批次 probe 记账具备确定语义后删除对应拒绝行；百分比只驱动既有失败干预与补偿边界。
- 测试解锁点：解锁 0%、100%、临界上下一侧、多批次汇总及任一 `uncertain` 优先停止测试；保留 M0 任一 probe 失败即触发的回归。

## 非 Manifest 挂点

### xxhash64 hash 对账

- 当前声明：`Xxhash64Reconciler` 实现 `Reconciler`，任何调用都返回 `ReconcileError::Unimplemented("xxhash64")`。
- 特征开关：`fouettes-agent-core` 的 `m1-xxhash64` 仅为占位；启用它也不会选择 hash 对账或改变 M0 行为。
- 生产边界：回滚仍固定使用 `SizeWalReconciler`；缺少可信证据时失败关闭，不降级为 `clean`。
- 启用清单：完成下述实测并评审证据格式后，才允许实现 hash 测量、持久化与对比，并增加跨版本兼容和故障注入测试。

#### 字节确定性实测计划（不实现）

1. 固定并记录 SQLite 版本、编译选项、page size、编码、journal mode 与 `VACUUM INTO` 参数；同一逻辑数据库重复 checkpoint(TRUNCATE) 和快照，比较完整主文件字节。
2. 分别覆盖空表、删除后 freelist、不同插入/删除顺序、索引重建、页分裂与同尺寸内容替换，记录逻辑内容相同而字节不同的反例。
3. 覆盖 adapter 写入前后、崩溃恢复、WAL 归零失败、并发写与快照发布边界，确认测量期间写锁和 data version 约束仍不可绕过。
4. 若存在字节差异，先定义规范化或可重复的输入边界；不得直接比较不稳定文件字节，也不得把 hash 相等解释为跨 SQLite 版本的逻辑相等。
5. 实测通过后再固定 xxhash64 的输入字节、字节序、种子、摘要编码和共享测试向量，并验证损坏、截断、算法标识不符与证据缺失全部失败关闭。

### seccomp 与 Landlock 沙箱

- 当前声明：`SeccompSandbox` 与 `LandlockSandbox` 调用即返回未实现错误，不执行准备工作或系统调用。
- 强制边界：生产路径仍使用 `M0Sandbox`；后续加固只能叠加在受控 helper、非 root 身份、cgroup v2 和只读挂载视图之上，见 `docs/adr/0002-executor-sandbox.md`。
- 启用清单：先形成独立 ADR、最小规则集与失败关闭语义，再验证规则安装失败、exec 边界、后代清理和既有沙箱回归；不得增加关闭沙箱的配置。

### saga 状态表

- 当前声明：迁移 `0015_saga_states.sql` 只建立空的 `saga_states(goal_id, step, status, updated_at)` 表。
- 行为边界：没有 saga store、planner、状态机或补偿写入方；现有 `goal_orchestrations` 与 M0 单节点流程不变。
- 启用清单：多节点 saga 契约评审后确定封闭状态集合、游标所有权、恢复与幂等约束，再实现事务访问并解锁 canary 切换测试。
