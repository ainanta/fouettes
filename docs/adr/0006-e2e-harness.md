# ADR-0006: pytest 进程级 E2E 基座与特权清理边界

- 状态：已接受
- 日期：2026-12-01
- 决策人：nighthecate

## 背景

出口标准需要真实单 Hub、单 Agent、Gleam Executor 与示例服务的进程级验证。既有场景各自管理端口、证书和进程，存在端口复用竞态、class 级共享状态与清理不完整的问题。新基座必须让用例只经 CLI/9P 观测系统，同时保留 Agent 的强制沙箱，不能为普通开发机增加关闭沙箱的路径。

## 决策

采用 **Python pytest + 标准库 subprocess** 实现 `e2e/` harness。每个用例创建独立临时根目录，使用 `fouettes-ca` 生成独立 CA、服务端、运维和开发证书；示例动词通过 `scripts/register-verbs.sh` 的服务端签名管理入口注册。Hub 的 9P 与 Intent 端口均配置为 0，从日志读取实际端口，避免预留端口再释放的竞态。

Hub、Agent、直接启动的 Web 服务各自使用独立进程组，输出持续写入每用例日志。Agent 的就绪必须同时满足 Executor 注册日志与 `fouettes verbs list --json` 可见六个示例动词；长期进程提前退出即使状态为 0 也判失败。失败时汇总各有界日志，不记录密钥材料或完整进程环境。

真实沙箱自检只在一次性 Linux 特权编排环境运行。编排器负责目录与 cgroup 清理，Agent 通过 `setpriv` 降权到 `fouettes-agent`；Executor 仍只能经固定 sudo helper 启动。清理覆盖进程组、适配器分离的 Web session、Executor cgroup 与空 cgroup 目录。未准备的环境明确 skip，CI 必须验证自检实际执行而非把 skip 当作通过。

`just e2e` 独立于 `just ci`，CI 使用单独 job。Linux 内核 9P 挂载在缺少 mTLS 到内核传输桥时不伪造挂载成功，本阶段不启用该可选测试。

## 后果

- 正面：真实协议边界、每用例隔离、无端口预占竞态、失败诊断与确定性清理集中在一个可复用接口；生产配置没有测试旁路。
- 负面：新增固定 pytest 开发依赖；真实拓扑自检需要特权 Linux 编排器、系统测试账户与固定 sudoers 规则，普通本地运行会明确跳过该自检。
- 放弃：Rust 进程库、共享静态 PKI、直接 SQL 观测、FakeNode 代替 Agent、为 Executor 提供无沙箱启动方式。它们分别增加重复实现、共享状态、内部 API 耦合或破坏强制安全边界。

## 补充：出口标准 2 与 7 的受限 SQL 例外

出口标准 2 的冷 Goal 构造无法经公共写路径完成，出口标准 7 的拒绝没有已分配 Goal id 可供 `goal show` 查询。仅为这两项验收允许测试专用 SQL：将已完成 Goal 的 `finished_at` 调整为八天前，以及只读核对 `/goal/new` 的 `goal.rejected` 审计与空 `goals` 表。其余执行与渲染观测仍必须经 CLI/9P；不得把该例外扩展为普通运行状态查询或生产测试旁路。

## 参考

- `docs/fouettes-spec.md` §2、§5.4、§9
- `docs/adr/0002-executor-sandbox.md`
- `docs/adapter-contract.md`
- `executors/gleam-ref/README.md`
