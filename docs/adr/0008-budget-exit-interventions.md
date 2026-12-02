# ADR-0008: 五项预算统一干预与独立补偿账务

- 状态：已接受
- 日期：2026-12-03
- 决策人：nighthecate

## 背景

出口验证要求五项预算违反都使 Goal 失败、执行已有成功动作的补偿并留下可渲染的超限审计。此前 cooldown 与 commit-window 只拒绝 replan；正向动作与补偿共享 max-actions，动作额度耗尽后补偿必然无法准入。ADR-0006 的进程观测边界也需要覆盖没有客户端控制路径的内部 replan 请求。

## 决策

1. `max-actions`、`max-replans`、`deadline`、`replan-cooldown` 与 `plan-commit-window` 的违反均触发同一失败干预。审计使用稳定的 kebab-case 维度名；已有成功动作按原逆序补偿，补偿完成后进入 `failed-rolled-back`。
2. 正向动作与 probe 使用原有 action 账本；补偿及批准 continuation 使用独立的 compensation 账本。两个账本分别以 max-actions 为上限，均有预扣、在途与幂等结算，失败不退还。干预结算两个账本的全部在途预扣。补偿额度仍可在异常或过多 continuation 下耗尽，此时进入 `failed-unresolved`。
3. replan 不新增客户端控制路径。进程级 E2E 可通过仓库内的本地测试驱动调用 Hub 内部 replan 接口；该驱动不得进入生产二进制。Goal 状态、补偿、审计与账务的观测仍只使用 CLI/9P，禁止直接 SQL 观测。此例外仅补充 ADR-0006 的内部 planner 输入来源，不改变其他进程隔离与清理约束。
4. `/config` 是运维视图的命名空间目录，合成权限为 `0700`；开发视图不可见。服务端越权拒绝写 audit，但响应继续按既有 ENOENT/EPERM 规则隐藏路径存在性。

## 后果

- 正面：五类超限都有一致的失败、补偿与审计语义；max-actions 超限后能够实际补偿；内部 replan 可在真实进程拓扑中确定性验证。
- 负面：账务迁移与公开 Goal 报告增加补偿计数；本地测试驱动对内部 replan 函数签名保持窄耦合。
- 放弃：新增外部 replan 控制路径；让补偿绕过持久账务；通过直接 SQL 或 Hub 内部读取替代公开观测。

## 参考

- `docs/fouettes-spec.md` §4.2、§4.3、§9
- `docs/adr/0006-e2e-harness.md`
