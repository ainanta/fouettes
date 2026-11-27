# ADR-0007: M0 服务端计划与数据快照引用绑定

- 状态：已接受
- 日期：2026-12-02
- 决策人：nighthecate

## 背景

Goal 提交、动作编排和 Agent 快照钩子已分别实现，但进程级路径仍有两处断点：接受 Goal 后没有生产调用方提供普通动作；数据逆操作需要 Agent 执行前生成的快照标识，Hub 却不能在派发时预知该标识。直接读取 Agent journal 或把内部函数暴露给测试会越过协议边界。

## 决策

1. Hub 启动时可从 `FOUETTES_HUB_PLAYBOOK_PATH` 读取服务端本地 JSON playbook。每个条目以 Goal 类型和服务名为键，动作只包含注册动词名、确定性 CBOR 参数和逆操作参数的十六进制形式。客户端不能提供或修改计划。缺省空配置不自动建立编排游标，保持既有部署行为；已配置 playbook 缺少目标键时 Goal 失败关闭。
2. 首次调度前，Hub 把完整动作序列复制到 `goal_plan_actions`，同时创建 actions 游标。之后按持久序号一次派发一个动作，前一动作成功才派发下一动作；动作失败进入既有补偿策略，全部成功后才进入 probe。运行中修改 playbook 不影响已接受 Goal。
3. Agent 数据类成功响应使用既有 `result` 状态并增加可选 `snapshot_id`。原始执行结果字节不变；该字段登记在 Intent 响应可见性白名单。无快照引用的旧结果编码保持兼容，缓存重报从持久 before-image 恢复同一引用。
4. 数据动作的持久逆操作先保存不含 `snapshot_id` 的封闭模板。Hub 在同一终态响应事务内验证数据动作、规范 ULID 和模板，并补全 `goal_work.inverse_args`。非数据动作携带引用、需要引用的 Goal 动作缺失引用或绑定不命中均拒绝，不读取 Agent 本地数据库。
5. 首次补偿使用 Goal 的总 deadline，避免长 probe 观察窗继承已经过期的单动作 deadline。若补偿由已经到期的 Goal deadline 触发，干预事务会持久化 `changed_at + 10min` 的补偿专用期限，原期限字段不变，预算准入和后续过期扫描改用该期限。批准 continuation 仍保留原补偿 Intent 的 deadline，批准超时语义不变。
6. `svc/<service>.healthy` 统一解析到注册动词 `svc.healthy`，target 保留实际服务。示例实现对 Web 使用真实 HTTP probe，对 SQLite 使用只读连接和固定表查询；示例 `db.write` 的逆操作为同样强制对账与批准的 `quarantine-restore`，不依赖 systemd。

## 后果

- 正面：公开 CLI/9P 可以驱动完整 deploy、heal、probe、逆序补偿和人工批准链；计划与快照引用都有持久证据，测试不需要内部 API 或数据库造状态。
- 负面：新增服务端 playbook 配置、迁移 0016 和一种兼容结果载荷。空配置不会自动推进 accepted Goal；部署示例服务时必须显式配置受信 playbook。
- 回滚：撤销代码可移除新调度入口；已应用迁移的数据库需要保留备份，源码回滚不删除或改写既有 Goal、响应和计划行。

## 参考

- `docs/fouettes-spec.md` §3.3、§4.2、§5.1、§6
- `docs/adr/0004-sqlite-snapshot-hook.md`
- `docs/adr/0006-e2e-harness.md`
