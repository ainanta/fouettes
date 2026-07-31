# ADR-0003: 内置回滚使用受控 systemctl helper 与原子文件替换

- 状态：已接受
- 日期：2026-11-17
- 决策人：nighthecate

## 背景

五个回滚能力必须在 Agent 进程内分发，不能依赖可替换的 Executor。与此同时，普通 Agent 固定以非 root 身份运行，不能直接获得 systemd 管理权限。服务控制还需要明确超时，文件回滚不能在写入中途暴露残缺内容。

## 决策

1. `service-stop` 与 `service-start` 使用 `systemctl` 子进程，不引入 D-Bus 客户端依赖。普通 Agent 通过非交互 sudo 调用同二进制的固定 `--service-control` 入口；helper 只接受 stop/start、经过严格校验的 `.service` 单元名和超时毫秒数，固定执行 `/usr/bin/systemctl`，不接受 shell、任意程序或任意参数。
2. helper 对 systemctl 实施内部超时并终止、回收子进程；普通 Agent 另有外层等待上限。服务不存在、超时、拒绝和 helper 不可用分别映射为稳定错误码。systemd 输出不进入结果或日志。
3. 五个名称组成编译期封闭表，全部声明为幂等。Agent 不允许 Executor 路由占用这些名称，Hub 注册表拒绝同名注册。内置 Intent 的幂等元数据与表不一致时拒绝准入。
4. `config-restore` 只读取指定来源 journal 行的 before-image，且来源 target 必须与恢复 target 相同。配置 before-image 使用封闭确定性 CBOR map `{"config": bytes}` 包装原始内容，目标原本不存在时使用 `{"config": null}`；旧空 map 或其他格式一律拒绝。配置与快照恢复均使用目标同目录临时文件、文件同步、rename 和父目录同步；临时文件先通过 `fchown` 保留目标 uid/gid，再恢复权限位，无法保留属主时恢复失败，不得返回成功。
5. 快照读取路径固定为 `quarantine/snapshots/<svc>/<ULID>.db`；service 是受限单路径段，ULID 必须采用规范大写形式，来源必须是普通非符号链接文件。SQLite 回滚的 Intent target 可以是 Hub 路由形式 `/svc/<svc>`，Agent 仅从本地配置解析实际源路径；绝对路径形式仍须与该配置完全一致。对账放行后、任何服务或文件修改前，Agent 复核源状态并以 `BEGIN IMMEDIATE` 持有写锁直至 rename 完成；并发写入需要重新批准。预检时打开的快照描述符持续持有到原子替换完成，停服后不按路径重开，因此 retention 在回滚期间 unlink 快照路径也不会使恢复失去数据源。`snapshot-replace` 随后依次停止服务、原子替换、尝试启动；替换失败后仍尝试启动，结果记录实际停机毫秒数。
6. 本决策只消费既有快照，不实现 checkpoint 或快照生成。

## 后果

- 正面：回滚不经过 Executor 通道；特权面只有固定服务控制入口；五个能力可以沿既有 journal 状态机恢复与重报；原子替换避免半成品目标文件。
- 负面：部署需要 `/usr/bin/systemctl`、sudoers 新规则和可管理目标单元的权限；helper 的轮询等待只面向单次 systemctl 调用，不提供通用服务管理协议。
- 验证：普通质量门使用注入的服务执行器覆盖成功、缺失、超时及顺序，不访问真实 systemd。安装后的真实 systemd 权限与服务行为仍需在目标节点单独验证。
- 回滚：撤销代码提交可移除能力与 helper 调用；节点上已安装的 sudoers 规则必须随安装回滚单独移除，不能保留一个无调用方的特权入口。

## 参考

- `docs/fouettes-spec.md` §5.3、§5.4、§6.2
- `docs/adr/0002-executor-sandbox.md`
- `scripts/fouettes-agent.sudoers`
- `systemctl(1)`、`sudoers(5)`、`rename(2)` 手册
