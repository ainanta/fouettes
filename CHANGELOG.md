# Changelog

## [Unreleased] M1

M1 从 `v0.1.0-m0` 基线开始。启用能力前必须完成 `docs/m1-readiness.md` 中对应前提、事务与恢复契约，并删除相应静态拒绝行；不能只打开 feature 或绕过 M0 校验。

首批挂点：

- `strategy.canary`：多节点 saga、持久游标、分批探活和恰好一次结算。
- `delivery.queue`：离线队列、TTL、目标锁排队、重连投递和 fencing。
- `abort.probe-fail-rate`：有 canary 批次语义后的逐批失败率触发。
- `saga_states`：封闭状态机、事务访问、恢复和补偿写入方。
- xxhash64 对账：先完成 SQLite 字节确定性实测、证据格式和跨版本故障注入。

## [v0.1.0-m0] - 2026-12-27

### M0 范围

- 单 Hub、单 Agent，同机经 loopback TCP 和 TLS 1.3 mTLS 运行真实 9P 与 Intent 协议。
- 注册表实时命名空间、QID、动词管道、Manifest v2、服务端 playbook、探活、目标锁和逆序补偿。
- 五项预算的准入、预扣、结算和失败干预，正向与补偿独立记账。
- Agent journal、幂等恢复、fencing、断链限制、五个内置回滚能力和强制 Linux 沙箱。
- SQLite 快照、基础写入对账、人工批准闸门和 quarantine retention。
- 运维/开发双密钥、audit v1、冷 Goal 只读报告、MCP 四工具与 Tasks/MRTR、注册表卡片和 skill 发布包。

### 最终审计修正

- `goal show` 现完整渲染事件时 QID、verb、参数哈希和结果哈希。
- 在线节点前置条件使用实时租约投影，不虚构尚未落地的服务状态。
- 快照 ULID 的时钟和随机源均可注入，数据库路径重合在启动前拒绝。
- OOM 与清理失败同时发生时保留 OOM 事件，并以清理失败作为安全终态。
- 补齐快照引用负向、独立补偿额度及 action/probe/compensation 恢复重发覆盖。
- 旧 Agent 进程套件在特权编排器中以非 root 身份运行，并覆盖逐 Intent 递增 fencing 与全部崩溃恢复点。

### 验证

发布证据和逐项规格映射见 `docs/spec-compliance.md`。质量门包括 `just ci`、真实特权 `just test-sandbox`、跨语言协议向量和连续三次完整 `just e2e`。特权测试的环境 skip 不计为通过。

### 已知限制

- 仅支持单节点 M0；多节点 saga、canary、离线 queue/TTL 和百分比 abort 均明确拒绝。
- 数据对账使用 size/WAL 基础版；等长内容变化和部分 SQLite 页布局变化属于检测边界，hash 对账留待 M1。
- 正常 enrollment 不签发紧急类别；预留批准路径不代表已取得紧急密钥发放能力。
- Windows 节点、seccomp/Landlock 加固和安全攻击语料回归集不在 M0。
- Linux 内核挂载需要外部受信 mTLS 传输桥，并必须使用 `cache=none`；已验证人员入口是自带 CLI。
- 自动推进 Goal 需要受信服务端 playbook；缺省空配置不会自动建立编排游标。
- Goal 完结满 7 天退出热命名空间，冷态查询依赖保留的 Hub SQLite 数据库；审计 replay 只覆盖执行面。
