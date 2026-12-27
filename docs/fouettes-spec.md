# Fouettes 技术实现方案

## 0. 定位

将系统资源抽象为 9P 虚拟磁盘上的受控动词命名空间，AI 以受限执行者的角色在服务器侧硬约束内操作资源；所有强制逻辑由服务器实现，所有状态变更可审计、可回滚。

核心流程：人员下发 manifest → AI 查询状态 → 执行动词 → 探活验证 → 成功或回滚 → 人员查看结果。

---

## 1. 技术栈与模块划分

| 模块 | 语言 | 职责 | 对外接口 |
|------|------|------|----------|
| Hub | Gleam/BEAM | 9P server、goal engine、registry、audit、saga 编排（多节点阶段启用） | 9P 协议 + intent 下发 |
| Agent | Rust | 验签、executor 监管、本地 journal、quarantine、fencing、内置回滚 | intent 协议 + executor 协议 |
| Executor | 任意（Gleam 参考实现，Python 第二） | 具体动词逻辑 | stdin/stdout CBOR 帧协议，无例外 |

系统只定义三条协议边界；每增加一条协议都会形成长期维护成本：
- hub↔agent：intent 协议
- agent↔executor：stdio 帧协议
- AI/human↔hub：9P 协议（MCP 桥构建于 9P 之上）

**硬性约束**：
- 语言可在 executor 层自由扩展，其他层语言固定。
- Rust agent 是唯一直接部署在节点上的组件。
- Gleam 脚本热加载保留，定位为 Gleam executor 进程内的一项能力（Gleam executor 进程由 Rust agent 监管）。

---

## 2. 协议族

### 2.1 9P 面（hub）

- 协商 **9P2000.L**，仅实现命名空间所需的 op：Tversion/Tattach/Twalk/Tread/Twrite/Tstat(getattr)/Tclunk。symlink/xattr/lock/wstat-chmod 一律返回 EOPNOTSUPP。
  - 裁剪理由：命名空间是注册表的投影，而非真实文件系统（见 §3.1）；未使用的 op 只会扩大攻击面。
- **合成 mode 位**：服务 ctl 动词 `0600`（读写，读取返回公开定义，写入提交命令），`/goal/new` 与批准 ctl `0200`（只写），status `0400`、config 目录按密钥 `0700`。内核客户端天然提供前置拦截，服务器侧强制照旧执行，两层互不替代。越权 walk/read/stat 写入 `namespace.access_rejected` audit，响应仍按既有 ENOENT/EPERM 规则隐藏路径存在性。
- **挂载强制 `cache=none`**：内核属性缓存会导致 status 刷新不可见，该兼容性代价写入运维文档。
- **Twrite = 一次完整的动词消息**，body 上限 64KiB，超限返回 Rerror。
- 认证在连接层完成：mTLS，证书即密钥（由 enrollment CA 签发）。Tattach 仅选择视图，无会话状态。
  - 9P 监听仅接受 TLS 1.3，强制 `verify_peer + fail_if_no_peer_cert`；无证书、错 CA、被吊销证书及 TLS 1.2 均在进入 9P 分派前拒绝，不提供跳过证书校验的开关。
  - 证书通用名与 DNS SAN 表示身份；扩展 `1.3.6.1.4.1.57264.1.1`、`1.3.6.1.4.1.57264.1.2` 分别以原始 UTF-8 字节编码 `key_class`、`node_class`。M0 正常只接受 `operations`、`development`；预留的 `emergency` 仅在 9P 人工批准通道接受，不获得注册评审或 Agent 身份权限，正常 enrollment 不签发该类别。
  - 服务端必须通过 `FOUETTES_HUB_TLS_CA_CERT`、`FOUETTES_HUB_TLS_SERVER_CERT`、`FOUETTES_HUB_TLS_SERVER_KEY`、`FOUETTES_HUB_TLS_REVOCATIONS` 提供全部文件，缺失或空值均拒绝启动。
  - M0 吊销列表为十六进制证书序列号的静态文本，启动时加载；修改后重启 Hub 生效。密钥材料目录 `config/` 必须为 `0700`，私钥文件由 CA 工具以 `0600` 排他创建；仅 `pki/testdata/` 可提交明确标注的测试私钥。
- 内核挂载仅支持 Linux；Windows 上的人员访问走自带 CLI（内部为 9P client）。

### 2.2 Intent 面（hub→agent，本地模式 = loopback TCP）

同机部署仍走真实协议，不走 in-process 调用——否则接入真实节点时协议层会出现大量意外问题。mTLS：agent 出向连接，证书即节点身份。

- Intent 监听与 9P 监听分离，仅绑定 loopback；端口由 `FOUETTES_HUB_INTENT_PORT` 配置，默认 `5641`。Agent 通过 `FOUETTES_AGENT_HUB_ADDR` 连接，默认 `localhost:5641`，主机名同时用于 TLS 服务端身份验证。
- Agent 必须提供 `FOUETTES_AGENT_TLS_CA_CERT`、`FOUETTES_AGENT_TLS_CERT`、`FOUETTES_AGENT_TLS_KEY`，不存在跳过证书校验的开关。续租间隔与 TTL 分别由 `FOUETTES_AGENT_LEASE_RENEW_MS`、`FOUETTES_AGENT_LEASE_TTL_MS` 配置，默认 1000/5000 毫秒且续租间隔必须小于 TTL；重连初始/最大退避由 `FOUETTES_AGENT_RECONNECT_INITIAL_MS`、`FOUETTES_AGENT_RECONNECT_MAX_MS` 配置，默认 200/5000 毫秒。
- Agent 本地 journal 路径由 `FOUETTES_AGENT_JOURNAL_PATH` 配置，默认 `fouettes-agent.db`，必须使用独立于 Hub 数据库的 SQLite 文件；空路径拒绝启动。数据服务 SQLite 来源由 `FOUETTES_AGENT_SQLITE_SOURCES` 配置，是服务名到本机绝对路径的 JSON object，默认 `{}`；Intent 不得指定宿主机源路径，数据动词缺少本地映射时快照失败且不执行。内置服务控制超时由 `FOUETTES_AGENT_SERVICE_TIMEOUT_MS` 配置，默认 30000 毫秒且必须为正。
- 快照所在卷的最低可用字节数由 `FOUETTES_AGENT_SNAPSHOT_MIN_FREE_BYTES` 配置，默认 268435456；后台清扫周期由 `FOUETTES_AGENT_SNAPSHOT_SWEEP_INTERVAL_MS` 配置，默认 3600000 毫秒，二者必须为正。每服务保留最近 3 份及 7 天 TTL 是固定恢复契约，不提供放宽开关。
- Executor 启动清单由 `FOUETTES_AGENT_EXECUTORS` 配置，是 `[{"name":"...","program":"...","args":["..."],"verbs":["..."]}]` 形式的 JSON 数组，默认空数组；`program/args` 不经过 shell，name 必须唯一，verb 必须非空且全局唯一，内置回滚名称不得分配给 executor。握手、health、TERM/KILL 宽限、重启初始/最大退避分别由 `FOUETTES_AGENT_EXECUTOR_HANDSHAKE_TIMEOUT_MS`、`FOUETTES_AGENT_EXECUTOR_HEALTH_TIMEOUT_MS`、`FOUETTES_AGENT_EXECUTOR_TERMINATION_GRACE_MS`、`FOUETTES_AGENT_EXECUTOR_RESTART_INITIAL_MS`、`FOUETTES_AGENT_EXECUTOR_RESTART_MAX_MS` 配置，默认 2000/3000/500/100/2000 毫秒；`FOUETTES_AGENT_EXECUTOR_MAX_RESTARTS` 是每种 executor 在 agent 生命周期内的总重启预算，默认 5，允许配置为 0。
- Executor 沙箱没有关闭开关。`FOUETTES_AGENT_SANDBOX_CPU_QUOTA_PERCENT`、`FOUETTES_AGENT_SANDBOX_MEMORY_MAX_BYTES`、`FOUETTES_AGENT_SANDBOX_PIDS_MAX` 分别配置 CPU 单核百分比、内存字节数与任务数上限，默认 100、268435456、64，必须为正。cgroup、工作区、quarantine 根目录分别由 `FOUETTES_AGENT_SANDBOX_CGROUP_ROOT`、`FOUETTES_AGENT_SANDBOX_WORK_ROOT`、`FOUETTES_AGENT_SANDBOX_QUARANTINE_ROOT` 配置；helper 与 sudo 的绝对路径由 `FOUETTES_AGENT_SANDBOX_HELPER_PATH`、`FOUETTES_AGENT_SANDBOX_SUDO_PATH` 配置。默认值见 `config/agent.env.example`。
- 传输帧为四字节大端长度前缀加封闭确定性 CBOR envelope，body 上限 1 MiB。控制消息承载租约请求/授予及关键 executor 事件；Intent 与 ACK/result/failure/uncertain/rejected 以嵌套原始 CBOR 字节承载，字段与拒绝规则见 `proto/intent.cddl`，未知类型、错误方向、缺字段及变体外字段一律拒绝。`failure` 是带 `error { code, message }` 的确定执行失败，与成功和不确定终态严格区分；`rejected` 仅表示执行前的 fencing 或断链准入拒收，不表示执行结果不确定，也不触发 uncertain 审计与人工处理。握手拒绝与重启耗尽事件仅包含 executor 种类、封闭事件类别及非机密诊断，不携带命令参数或执行载荷，取得租约后发送，断链期间待报。
- 数据类成功 `result` 可额外携带规范 `snapshot_id`，其值来自 Agent 持久 before-image；原始 result 字节不变，无该字段的旧结果编码保持兼容。字段仅用于绑定同一 Goal 数据动作的恢复模板，非数据工作不得携带。
- Hub 从已验证证书取得节点名与 node_class，以 DER 证书的小写 SHA-256 指纹核验持久身份；同名异证书或 node_class 变化拒绝续租。连接建立与周期消息均通过 P15 事务续租。断连只停止续租，不立即删除租约或提升 epoch；后台仅按 `expires_at <= now` 过期租约并单调 fencing，重连不引入其他死亡信号。

```cddl
intent = {
  intent_id: bytes,            ; ULID
  goal_id: text,
  fencing_token: uint,         ; hub 身份层单调序号
  idempotency_key: text,       ; 全局唯一
  ? idempotent: bool,          ; 旧记录缺省 false，新 Intent 显式携带
  ? touches_data: bool,        ; 旧记录缺省 false，新 Intent 显式携带
  verb: text,
  target: text,                ; /svc/web
  args: bytes,                ; CBOR
  deadline: uint,
  saga: { step: uint, compensation: [+ text] }
}
```

### 2.3 Executor 面（agent→executor）

长度前缀 CBOR 帧，五种消息：`register / invoke / progress / result / health`。tokio 监管子进程：超时终止、异常退出拉起、握手失败拒绝注册。

每种 executor 只有一个子进程并串行处理 invoke，不同种类各自独立。首帧必须是有界的合法 `register`，其 executor 名称和 verb 列表必须与启动清单完全一致，否则终止实例且绝不发送 invoke。stdout 由独立异步读取任务解码，监管循环不取消半帧读取；stdin/stdout 全部使用非阻塞异步 IO。注册成功后按 verb 白名单路由；健康窗口内未收到合法 `health`、收到 `unhealthy`、非法帧、子进程退出均使当前实例不可用。invoke 使用 Intent 绝对 deadline，超时或实例不可用先发送 TERM，宽限后 KILL，迟到结果不得改判。进行中的调用形成确定失败终态；实例按注册配置退避拉起，预算耗尽后停止该种类并上报 Hub，agent 本身保持运行。

成功 result 的 `data_write_proof` 是 touches_data 工作必需的封闭可选字段，非数据成功不得携带。字段包含写前/写后 `size`、`wal_frames` 与同连接 `data_version`；数据 adapter 还须把当前 `intent_id` 与数据修改同事务写入 `_fouettes_write_attribution`。缺失证明、版本变化、基线或写后实测不匹配均形成确定失败，不生成成功归因。

---

## 3. Hub 设计

### 3.1 命名空间 = 注册表投影，无树存储

树是三个来源的投影：静态骨架（常量）、身份层注册表（节点/租约 → 目录存在性）、动词注册表（ctl 文件存在性）。

**readdir = SQL**：`Tread /svc/` 即 `nodes JOIN leases`；`Tread .../ctl/` 即 `verbs WHERE node_class = ?`。注册表即改即生效，不存在缓存一致性问题——因为没有缓存层。仅有的连接本地例外是 `/sys/last-accepted` 与 `/sys/last-rejection`：前者只关联同一顺序连接上最近一次成功 `Twrite`；后者在 Goal 提交被结构化拒绝时保存封闭确定性 CBOR map `code / field / reason / reserved_until`，无拒绝时为 CBOR null。9P2000.L 的 `Rlerror` 仍只返回 errno，CLI 在同一连接读取该诊断并渲染非机密原因。每次 `Twrite` 先清空两种回执，重新协商亦重置；拒绝诊断不复制 manifest 原文、密钥材料或内部错误。

`/intent/<32位小写hex>/status|events` 是独立 ctl Intent 的只读生命周期投影，事实源仍为 `twrite_journal`、`intent_responses` 与 audit。status 至少包含 `intent_id / goal_id / state / result / reason / received_at`；state 为 `accepted / result / failure / uncertain / rejected`。events 由受理、首条准入拒收与可选终态按序重建，后续不同 reason 的拒收仍可追加 audit，但不得替换已发布事件；终态后的迟到拒收直接忽略，且不改变账务、审计或事件。已有字节前缀不随后续响应变化。准入拒收追加 `intent.rejected` 审计但不写终态响应表；若之后出现合法终态，终态优先。Goal 继续使用原有 `/goal/<id>/status|events`，两种投影均不得缓存。

**qid**：`qid.path = FNV-1a 64(canonical path)`，纯函数、无状态、重启免恢复；`type` 来自骨架/注册表；`version` 为登记项单调计数（SQLite 持久化），成功 Twrite 后 +1。采用路径哈希而非持久化 id 的理由：系统无 rename、无硬链接，哈希的失效场景不存在；纯函数意味着重启不需要恢复任何映射表。可读形式即路径本身；`fouettes qid <path>` CLI 打印三元组，审计中 path 与 qid 并排存储。readdir 以 `ORDER BY name` 保证稳定顺序。

canonical path 采用严格校验而非静默改写：根路径为 `/`；其余路径必须以一个 `/` 开头，不得包含空段、重复 `/`、`.`/`..` 段或末尾 `/`。哈希输入是路径的 UTF-8 原始字节，不做 Unicode 归一化。QID 的确定性 CBOR 形式固定为 `{"path": uint, "type": uint, "version": uint}`；普通文件 `type=0`，目录 `type=0x80`，`version` 为 u32。未写入路径的版本读取为 0，首次成功写入后为 1；版本只能通过原子 `bump_on_write` 递增。CLI 的本地计算命令没有骨架/注册表与 SQLite 上下文，输出的 `type=0/version=0` 仅是离线三元组默认值，不代表 Hub 已解析或持久化该路径。

### 3.2 动词注册表 DDL（可逆性约束的数据库形态）

```sql
CREATE TABLE verbs (
  name           TEXT PRIMARY KEY,        -- 'svc.stop'
  node_classes   TEXT NOT NULL,           -- 'prod,staging,sandbox' 位集
  applies_to     TEXT NOT NULL,           -- 'svc' | 'me' | 'sys.memory'...
  request_schema BLOB NOT NULL,           -- CBOR schema (CDDL 编译物)
  preconditions  TEXT NOT NULL,           -- 可求值表达式
  inverse        TEXT NOT NULL,           -- 逆操作动词名; 可逆性约束 = 本列无 NULL
  touches_data   INTEGER NOT NULL,
  snapshot_hook  TEXT,                    -- 碰数据必填,否则注册被拒
  timeout_ms     INTEGER NOT NULL,
  policy_default TEXT NOT NULL,           -- 服务作者声明的 abort/rollback 默认
  idempotent     INTEGER NOT NULL,        -- 崩后敢不敢自动重跑
  signature      BLOB NOT NULL,
  reviewers      TEXT NOT NULL,
  registered_at  INTEGER NOT NULL
);
```

“无逆操作不注册”由 DDL 层强制执行：DDL 层面不存在 NULL，应用层无需额外检查。“不存在通用 SQL/文件级动词”由注册评审环节保证，签名评审直接否决此类注册。`policy_default` 只接受封闭的 `abort` / `rollback`，其他值在验签与落库前拒绝。

### 3.3 Twrite 管道（hub 内）

```
Twrite → 解出 (qid, 连接上下文身份, body)
  → 视图鉴权: fid 的 (path, 可见性) 查表
  → 动词调度: 注册项 → CBOR schema 校验 → 前置条件求值
  → 目标锁检查（与 journal 落盘同一 BEGIN IMMEDIATE 事务）
  → journal: before-image + 意图先落盘(WAL),未落盘不许执行
  → intent 编码 → 发 agent
  → Rwrite 返回"已受理"
```

M0 的 Twrite 必须满足 `offset = 0`，body 直接是 args 的一个完整确定性 CBOR 项，不另加消息 envelope；verb 与 target 从 fid 路径取得。`request_schema` 的 M0 编译物使用封闭 CBOR 表达子集：文本 `"any"/"uint"/"int"/"number"/"text"/"bytes"/"bool"/"float"/"null"` 表示类型；普通 map 是字段名必须唯一且完全匹配的封闭 record；CBOR array 是定长 tuple；`{"array": schema}` 是同构数组；`{"choice": [schema, ...]}` 是非空选择；`{"const": value}` 表示字面量。其余 CBOR 值作为字面量。未知或畸形结构、缺字段、额外字段和类型不符均拒绝，不实现通用 CDDL 求值器。

前置条件采用白名单递归下降语法：`true`、`false`、括号、`!`、`&&`、`||`，以及 `service_exists("name")`、`state_equals("target", "state")`、`node_online("name")`；不支持任意代码求值。服务事实来自实时投影，节点在线与服务状态在所属身份层落地前没有虚构数据。

独立 ctl 写入的 Intent 元数据由 Hub 注入：16 字节二进制 ULID、基于同一标识的幂等键、注册表 `idempotent` 与 `touches_data` 标志、注入时钟计算的 Unix 毫秒 deadline、注册 inverse 构成的单步补偿；goal 在 P29 接线前为空字符串，fencing 在调度时从目标节点当前有效租约对应的身份记录读取。Hub journal 的 before-image 只记录写入前 path/target/QID 的确定性 CBOR 快照，不代表远端服务状态或数据快照；后者仍由 agent journal 与快照钩子负责。before-image、Intent 字节与 ctl QID 递增在同一 SQLite 事务中提交，提交失败不得调用 agent 通道。`Rwrite(count)` 仅确认已受理，绝不等待 agent 执行结果。

### 3.4 存储

Hub 侧 SQLite（WAL）：registry、journal/audit、goal 状态、租约。append-only 语义由表设计 + 应用层纪律保证，不自研裸文件 replay 工具。Intent 的 ACK 仅作传输确认，rejected 仅作准入退回，两者都不写终态表；result/uncertain 终态响应单独持久保存且不可更新、不可删除。相同终态重报幂等成功，不同终态复用同一 `intent_id` 一律拒绝。result 保存 Agent 上报的原始 CBOR 字节，不在 Hub 重新编码。

---

## 4. Goal 与 Planner

### 4.1 入口与提交时校验

**开工 = Twrite `/goal/new`**，body = manifest。校验与注册表的关系在**提交时由 hub 侧强制执行**：未注册服务、零命中 selector、未知动词 → 直接 Rerror。这与“AI 执行端拒绝非法工单”是两个层次：硬性 enforcement 在前，AI 不会收到非法 goal；AI 的取舍只发生在合法 goal 的范围内。

通过后：goal engine 记账、上目标锁、分配 id，`/goal/<id>/` 立即可见。

### 4.2 Manifest v2

```yaml
goal: deploy | heal | organize
target: { svc: web, nodes: { selector: {...} } }
constraints: [ {no-touch: svc/db} ]        # goal 只准收窄
budget:
  max-actions: 8
  max-replans: 2
  deadline: 10m
  replan-cooldown: 3        # 两次重规划最小间隔(步)
  plan-commit-window: 5     # 新计划至少执行的步数
strategy: { canary: [{count: 1}, {percent: 10}, {rest}] }
success: [ {probe: svc/web.healthy, duration: 300s} ]
abort:   { probe-fail-rate: 2% }
delivery: immediate | queue(ttl: 24h)
rollback: { scope: failed-stage, approval: human-if-data-written }  # 默认人工闸门
```

**M0 启用矩阵**——schema 只定义一份，M0 的“不支持”是提交校验器中的一张静态拒绝表，而非第二套格式（双份 manifest 即双份契约，属于技术债务）：

| 字段 | M0 状态 | 说明 |
|------|---------|------|
| `goal` | ✅ 启用 | `deploy`/`heal` 进出口标准；`organize` 接受但不纳入验证 |
| `target.nodes.selector` | ✅ 启用 | M0 一机一 agent，命中必须恰好 1 节点；多命中/零命中 = Rerror |
| `constraints` | ✅ 启用 | goal 只准收窄 |
| `budget` 五件套 | ✅ 启用 | cooldown / commit-window 单位为步；playbook 定默认，goal 只准收窄 |
| `success.probe` | ✅ 启用 | 探活是服务作者职责 |
| `rollback` | ✅ 启用 | M0 单节点，`scope` 仅 `failed-stage` 合法；`approval` 默认人工闸门 |
| `strategy.canary` | ❌ 预留 | 出现即 `Rlerror`，同连接诊断注明 `reserved until M1` |
| `abort.probe-fail-rate` | ⚠️ 半启用 | 百分比写法预留——无 canary 批次则无“批次失败率”。M0 语义 = 任一 probe 失败即触发回滚策略 |
| `delivery` | ⚠️ 半启用 | 仅 `immediate` 合法；`queue(ttl)` 报错 |

**为什么报错而不忽略**：静默忽略会让 AI 误以为 canary 生效、实际执行全量——造成策略漂移；更糟的是 `/goal/<id>/spec` 中存在 canary 而执行链为全量，审计链失真。报错与全局设计一致：AI 执行端不会收到非法 goal；`Rlerror` 返回稳定 errno，同连接 `/sys/last-rejection` 的结构化诊断注明预留版本，模型 replan 时自然避开，明确的错误信号优于静默忽略。

**预留字段是承诺字段**：schema 保留这些字段，对服务作者意味着格式定稿，无需猜测 M1 的格式；对 engine 意味着 M1 的切换成本是“从拒绝表删除一行”，而非修改格式；对 AI 意味着读取 `spec` 时看到完整定义，配合提交报错形成“知道存在、知道现在不可用”的精确认知——这是命名空间自描述设计哲学的延伸。

**两个切换点绑定能力前提**：`strategy.canary` ↔ 多节点 saga 编排；`delivery: queue` ↔ 离线节点队列与 intent 投递（见 §4.5）。M1 同步切换。

**探活与补偿编排（M0）**：Goal 动作由 Hub 内部 planner 边界按普通注册动词管道派发，同时持久化逆操作参数；planner 明确通知全部动作成功后才进入验证，不新增客户端控制路径。逆操作名称必须与注册表 `inverse` 一致；五个编译内置恢复能力可以作为 inverse 目标，不视为悬空引用。非法逆操作声明在动作受理时拒绝；补偿时仍无法形成合法参数或安全执行路径的，不猜测、不试执行，Goal 进入 `failed-unresolved`。

M0 动作来源是服务端本地 playbook，可由 `FOUETTES_HUB_PLAYBOOK_PATH` 指定 JSON 文件；键为 Goal 类型与服务名，动作参数和逆操作参数使用确定性 CBOR 十六进制，客户端不能下发或修改计划。缺省空配置不自动建立编排游标，已配置 playbook 缺少目标键则失败关闭。首次派发前完整计划复制到 `goal_plan_actions`，随后按持久序号一次执行一个动作，配置后续变化不改写已接受 Goal。`svc/<service>.<probe>` 映射到注册动词 `svc.<probe>`，target 仍为实际服务。

- 每个 success criterion 在观察窗开始时立即派发一次 probe，之后固定每 60 秒一次；只有 `next_probe_at < started_at + duration` 且已到调度点才派发。即使首次调度被延迟到观察窗之后，也必须先取得至少一次成功 probe，禁止零探活成功。criterion 按 manifest 顺序串行，同一 Goal 同时至多一个在途 probe。到达观察窗终点且至少一次成功、所有已派发 probe 均成功即通过；空 success 列表在动作完成后直接成功。probe 参数为空确定性 CBOR map，仍经过 registry/schema/precondition/journal/fencing/Agent 管道并计入 `max-actions`，发送或准入失败同样按失败处理。
- 任一 probe 确定失败都停止后续探活。只有 manifest 显式声明 rollback 且所有相关已派发动作与 probe 的 `policy_default` 都为 `rollback` 时才自动补偿；`abort` 或未知策略不能被 Goal 放宽。未启用自动补偿的失败进入 `failed-unresolved`。
- 补偿只覆盖成功执行的普通动作，严格按执行逆序逐动作派发；probe 自身不补偿。数据动作只允许经 `snapshot-replace` / `quarantine-restore` 进入既有对账与人工批准路径，注册 inverse 自身碰数据但绕过该路径时同样拒绝。补偿确定失败、参数拒绝或补偿预算耗尽都停止剩余补偿并进入 `failed-unresolved`；任何 `uncertain` 都优先停止全部自动工作。
- `awaiting-approval` 是中间状态，批准 continuation 只完成当前补偿步骤，不提前完结 Goal；全部逆操作成功后为 `failed-rolled-back`，全部 probe 通过后为 `success`。每次状态、result、events 与 audit 原子写入，目标锁仅在最终完结时释放。
- 数据动作执行前只持久化不含 `snapshot_id` 的封闭恢复模板。Agent 成功 result 携带实际快照标识后，Hub 在同一响应事务内校验并补全逆参数；缺失、错配或非数据引用均拒绝。首次补偿使用 Goal 总 deadline，避免长观察窗继承过期的单动作 deadline；批准 continuation 保留原补偿 Intent deadline。若补偿由已经到期的 Goal deadline 触发，则在同一干预事务写入 `changed_at + 10min` 的补偿专用期限；原 `deadline_at/deadline_ms` 不变，预算准入与后续过期扫描使用该持久补偿期限，补偿途中再次超限仍进入 `failed-unresolved`。
- 编排游标、工作角色与派发状态持久化。崩溃后未确认发送的工作按 journal 原 Intent 字节重发，不分配新 ID、不重复预扣；`uncertain` 或已完结 Goal 不重发。重复终态响应只驱动一次后续状态迁移。

### 4.3 预算记账

预算五件套由 Goal Engine 运行时强制执行（**准入 → 预扣 → 结算 → 干预**四段记账），不暴露为可选参数。后两件（cooldown / commit-window）用于防止 planning churn：默认值由 playbook 声明、goal 只能收窄。M0 内置 playbook 默认值为 `max-actions: 8`、`max-replans: 2`、`deadline: 10m`、`replan-cooldown: 3`、`plan-commit-window: 5`；接受 Goal 时持久化收窄后的生效值，而非每次派发重新解释 manifest。

- `max-actions` 在 Intent journal 的同一 `BEGIN IMMEDIATE` 事务内复查余量并预扣一步，直接调用底层 journal 也不能绕过。正向动作与 probe 使用 action 账本，补偿及批准 continuation 使用独立的 compensation 账本；两个账本分别以 max-actions 为上限。每个账本的恒等式均为“累计预扣 = 已结算 + 在途”；`ack` 保持在途，`result / failure / uncertain / rejected` 到达后幂等结算。**每个已派发 Intent 固定消耗其所属账本的一步，失败不退还**；发送失败按 `dispatch_failed` 结算，Goal 失败干预将两个账本的剩余在途统一按 `intervened` 结算，任何路径都不得遗留未结算预扣。分离额度保证 max-actions 超限后仍可补偿；补偿自身超过独立额度仍按补偿预算耗尽进入 `failed-unresolved`。
- replan 的“步”是 action 账本中已结算的正向动作与 probe 数，初始计划锚定第 0 步。只有被接受的内部 replan 才消耗一次 `max-replans` 并重置计划锚点；`max-replans` 耗尽、距上次 replan 小于 cooldown，或当前计划执行不足 commit-window，均触发失败干预。M0 的外部 replan 不等价于修改原 Goal，而是提交一个新 Goal，重新经过提交校验、预算收窄与目标锁检查。
- `deadline_at = created_at + deadline`，`now >= deadline_at` 即到期；派发时 `accepted_at` 已到期也会在 journal 事务内拒绝并干预，不依赖 reaper 的调度间隙。五件套任一维度超限均结算两个账本的剩余在途并写入 `goal.budget_exceeded` audit，detail 中的维度名固定为 `max-actions / max-replans / deadline / replan-cooldown / plan-commit-window`。需要补偿时 Goal 先进入非终态 `compensation-required`，保留目标锁并产生 `compensation_required` 的补偿干预，由补偿编排完成后再写终态；仍存活的人工闸门或补偿途中再次超限则直接转为 `failed-unresolved`。迟到响应可幂等结算账务但不得重开 Goal，重复 reaper 扫描不得重复干预。

### 4.4 生命周期

- 目录成员：`spec`（manifest 只读副本）、`status`、`result`、`events`、`audit-trail`、`ctl/`（含 `approve-rollback`）。
  - `spec` 是提交时保存的确定性 CBOR 原字节，写后内容与 QID version 均不随生命周期迁移变化。
  - `result` 在 Goal 完结后出现，保存完结时确定的原始 CBOR 结果字节，不由 Hub 重编码。
  - `events` 是可读 offset 的流，Tread 带 offset 天然分页。流由按 `sequence` 拼接的独立确定性 CBOR map 组成，每项包含 `action / detail / goal_id / occurred_at / sequence / status`；offset 是字节偏移而非事件序号，追加事件不得改变已有流前缀。
  - `status` 使用确定性 CBOR；存在不确定结果时顶层必须包含 `uncertain: true` 与 `details` 数组，每项包含 `intent_id` 和供人工审查的 `reason`，不得以一般完成状态掩盖。人工闸门另外包含 `state`、`awaiting_approval`、`failed_unresolved`、`approval_deadline` 与 `approval_intent_id`，醒目展示 `awaiting-approval` 和 `failed-unresolved`。`approval_intent_id` 固定为当前闸门的 original Intent，供客户端防止 sibling 任务误关联或误批准。
  - `audit-trail` 是 audit 表在本 goal 范围的**投影视图**（只读），不是第二份存储：审计的唯一事实源在 SQLite，命名空间只放投影，两边不存在同步问题。Goal 关联只是 audit 行内的可空索引列；每次读取仍实时查询 audit 表。
  - 除不可变 `spec` 外，各成员的 QID version 在自身内容或可见性变化时与对应状态写入同事务递增。
- **目标锁**：goal 接受时在同一 `BEGIN IMMEDIATE` 事务内获取 `target_locks` 锁，粒度 = 服务 + 节点集合，禁止全局大锁。目标集合与既有存活锁交集非空即冲突，**M0 语义为拒绝**：提交返回 `target_locked` 结构化拒绝、写 `goal.rejected` 审计并映射 Rerror(EBUSY)；排队语义随 `delivery: queue` 在 M1 启用。goal 外独立 ctl 与锁冲突时 Rerror(EBUSY)，其权威锁检查与 journal 落盘共享同一事务，禁止先查后改；goal 内 ctl 在本 goal 持锁时放行，同目标 ctl 由事务串行化按序执行。goal 进入终态时同事务释放锁；需补偿的失败 goal 其释放点后移到补偿完成，由补偿模块接线。Hub 启动时对账锁表与 goals 状态：已完结 goal 的残留锁清除并写 `goal.lock_reconciled` 审计，存活 goal 缺失的锁同事务补回，补锁冲突中止启动。
- **完成 7 天后转冷**：移出命名空间（热视图 = `finished_at IS NULL OR finished_at > now()-7d`；恰好满 7 天即转冷，终态时间统一取持久化的 `finished_at`），audit 永久保留且转冷不修改任何审计行。`fouettes goal show <id>` 与 `fouettes goal show <id> --json` 通过 `FOUETTES_HUB_DB_PATH`（默认 `fouettes-hub.db`）以只读 SQL 快照渲染：audit 是时间线主轴，Goal spec、Intent/结果、预算、锁与闸门从对应权威表补齐，不依赖命名空间或 Hub 在线；缺失数据库不得被空库替代。
- **异步语义**：Twrite 返回“已受理”，结果走 status/events 轮询。禁止同步等待 agent——在 9P 调用中隐藏 RPC 超时可能引发连锁故障。

### 4.5 投递语义

离线节点队列、TTL、失败补偿，多节点阶段启用，M0 不涉及（对应 manifest 的 `delivery: queue` 切换点）。

---

## 5. Agent 设计（Rust）

### 5.1 Journal 状态机（顺序是硬性约束）

```
received → before-image → executed → result
```

- `received` 落盘成功才 ACK hub。Agent journal 使用 WAL 与 `synchronous=FULL`；插入提交失败时不返回 ACK，也不执行 Intent。
- `before-image`：config 类读取当前状态；碰数据类先调快照钩子（见 §6）。进入 `executed` 的提交必须先于 executor 调用，使执行期间崩溃也能被恢复扫描识别。快照或 before-image 捕获失败时不得调用 executor；Agent 以仅有的失败例外边 `received → result(failure)` 持久化确定失败，不伪造 before-image，重复投递与恢复只重报该失败。正常成功路径不允许跳级。
- 崩溃恢复 = 扫描 journal 寻找断头行。`received` 补 ACK 后继续，`before-image` 从执行前阶段继续；`executed` 无 result 时按 Intent 中持久化的注册表幂等元数据判定：非数据幂等动词安全重放并保存结果；数据幂等动词若 `executed` 后中断，因缺少原执行窗口的持久事务证明而进入 `uncertain`，不得自动重放或补造归因；非幂等动词原子迁移到 `uncertain` 终态，之后只能重报、只能由人工动作解除，代码不存在自动清除路径。`result` 与 `uncertain` 均直接重报持久化内容，不再次调用 executor。
- 恢复扫描写 Agent 本地结构化日志；待 Hub 租约建立后，通过现有 Intent 响应通道上报 ACK/result/failure/uncertain。恢复扫描本身不产生 `rejected`；后者只用于实时准入拒收，不参与崩溃恢复。
- **有效恰好一次**：`idempotency_key` 唯一约束；相同键必须对应完全相同的规范化 Intent 语义，旧记录缺少可选字段与其显式默认值等价，冲突工作单直接拒绝。重复 Intent 在 `received`/`before-image` 时继续原流程；若 `executed` 的原调用仍在执行则只 ACK 并等待，当前串行 uplink 不会并发进入接收路径，因此实际收到 `executed` 重复即表示原流程已中断，ACK 后走幂等/uncertain 恢复决策而非无限等待。`result` 返回缓存的原始 CBOR 字节，`uncertain` 返回同一终态。除中断恢复明确允许的幂等重放外，这些路径均不额外调用 executor。完全相同的重复投递优先按本节去重；fencing 与 draining 的 `rejected` 仅用于此前未落盘的新工作，不覆盖已持久工作的恢复响应。
- **执行失败终态**：executor 返回的 `result.status = "failure"`、invoke 超时、子进程异常退出、health 失败及不可用实例都形成带稳定 `error.code` 和非机密 `error.message` 的确定失败；执行前快照失败使用同一 failure 响应，但不进入 `executed`。Agent journal 仍以 `result` 表示已形成确定终态，并通过独立错误字段区分成功与失败；成功保留原始输出字节，失败不伪造输出。失败缓存按原响应重报且不自动重试，Hub 以 `status = "failure"` 持久化，既不当作成功，也不触发 `uncertain` 的 emergency 审计。Agent 自身在 `executed` 后崩溃的恢复规则不变：幂等工作安全重放，非幂等工作进入 `uncertain`。
- **非幂等动词在 `executed` 后崩溃** → 标记为 `uncertain`，该 goal 停止自动补偿，升级人工处理。Hub 将终态响应与最高级 `emergency` 审计写入同一事务；`/goal/<id>/status` 包含 `uncertain: true` 及 `(intent_id, reason)` 详情。后续补偿触发器必须先查询 uncertain 守卫，结果不确定时停止一切自动处理。

### 5.2 Fencing

agent 持久化单行表 `fencing(epoch)`，记录最近准入的新 Intent token；收到的 token ≤ 持久化值即拒收并原路返回 `rejected(reason)`，不落盘也不执行。token > 持久化值时，epoch 提升与 `journal received` 插入必须在同一 SQLite 事务提交，任一步失败两者都不得生效。旧库升级时从既有 Intent 的最大 token 初始化该值，避免升级后重新准入延迟工作。Hub 为每个新 Intent 分配并持久化严格递增的 fencing token，不得把当前 epoch 重复用于多个新工作；分配后即使后续失败留下空洞也保持安全。hub 判定节点死亡后，身份层下发新 epoch 基线；旧积压 intent 延迟到达视为来自已失效会话的 intent。严格 `<=` 意味着同一 epoch 只准入一个新幂等键，完全重复投递仍按 §5.1 去重。

重连收到 lease grant 后，以 `max(local, hub_epoch - 1)` 校准本地下界且绝不回退：Hub epoch 是当前首个可准入 token，其前驱是兼容严格 `<=` 的最大安全持久值。校准持久化成功后才离开 draining 并接收新工作。

**断链期间的本地执行约束（三条禁止）**：只准完成已收到的 intent，不准开启新的 intent，不准自行重试 saga。连接丢失立即进入 draining，已接收的非终态 journal 行继续完成，ACK/result/failure/uncertain 仅进入待上报队列，重连校准后再发送；终态行不因 draining 重复排队。允许继续执行的理由：断链不等于节点死亡，完成已接收的工作是对可用性的最低承诺；设置禁止的理由：断链期间 hub 已失去对执行过程的观测，agent 的任何主动行为均无法审计。

### 5.3 内置回滚能力（executor 可替换设计）

以下回滚能力直接编译进 agent 二进制，不经过 executor 通道：`config-restore`（从 journal 写回）、`service-stop`、`service-start`（直连 systemd/sc.exe）、`quarantine-restore`、`snapshot-replace`（停止服务 → 替换快照 → 启动服务）。

能力清单只固定名称、不规定数量：此前 stop/start 按合并还是拆分统计曾产生口径歧义，因此本设计仅固定能力名称清单，清单即契约。

这些能力的依赖只有 agent 二进制 + journal + quarantine；代码量控制在单次审计可逐行审查的规模。代价是它们不经过签名注册表，以“规模小 + 版本审计”作为兜底——hub 断链时仍具备回滚能力，该代价可接受。五个名称是编译期封闭表，全部按幂等能力声明；Agent 拒绝把同名 verb 路由给 executor，Hub 拒绝同名注册，Intent 携带的幂等标志与表不一致时拒绝准入。

内置参数采用封闭确定性 CBOR map：service-stop/start 的 target 是 `.service` 单元名且 args 为空 map；config-restore 的 target 是绝对配置路径，args 为 `{"source_key": text}`，来源 journal 行必须已有 before-image 且 target 相同，配置镜像固定为 `{"config": bytes}`，目标原本不存在时使用 `{"config": null}`，旧空 map 不予解释；quarantine-restore 的 target 是绝对恢复路径或与服务相同的 `/svc/<svc>` 路由，args 为 `{"service": text, "snapshot_id": text}`；snapshot-replace 在此基础上增加 `unit` 字段。路由形式由 Agent 从本地配置解析实际源路径，不下发宿主机源路径；绝对路径也必须与该配置一致。两种 SQLite 恢复快照均接受仅由 Hub 批准 continuation 添加的可选 `approval: {"goal_id": text, "qid_path": uint}`；`qid_path` 必须等于该 goal 的 `/goal/<id>/ctl/approve-rollback` 路径哈希。初始执行不得携带该字段，Agent 对匹配证据也仍须重新对账。快照路径固定为 `quarantine/snapshots/<svc>/<ULID>.db`，ULID 必须为规范大写形式，来源必须是普通非符号链接文件。配置与快照恢复均通过同目录临时文件、同步、rename 与父目录同步完成原子替换；替换前保留 uid/gid 和权限位，无法保留属主时失败而非返回不可访问的成功结果。

服务控制采用无 shell 的 systemctl 子进程。普通 Agent 通过非交互 sudo 调用同二进制固定 `--service-control` 入口，helper 仅接受 stop/start、严格服务单元名和超时，不接收任意程序或参数；具体权限与超时边界见 `docs/adr/0003-builtin-rollback.md`。snapshot-replace 在快照预检通过后执行停止、替换、启动，替换失败后仍尝试启动，result 记录实际停机毫秒数。

组件层次：Watchdog（系统服务）在 agent 崩溃时负责拉起；agent 内置回滚能力；journal/quarantine 为回滚提供数据；executor 为无状态、可替换的执行组件。

### 5.4 Executor 沙箱

MVP：专用低权限用户 + cgroup v2，第一行代码起非 root。seccomp/Landlock 进 M2；Windows Job Objects 进 M3（Windows 节点本身 M0 不进，Job Objects 是 Windows 执行面加固，随 Windows 一起走）。

普通 Agent 固定以 `fouettes-agent` 非 root 系统用户运行，有效 UID 为 0 时拒绝进入配置与 journal 路径。Executor 固定以独立的 `fouettes-exec` 用户运行，账号 UID/GID 为 0 时 helper 拒绝启动；生产启动只能经过 root 所有的同二进制 `--sandbox-helper` 固定入口，由最小 sudoers 规则授权。helper 仅接收沙箱参数与 literal program/args，不提供通用特权命令，清除附加组后完成 setgid/setuid 与 `no_new_privs`。固定 `--sandbox-cleanup` 入口只负责向该 Executor 的 `cgroup.kill` 写入并等待清空；正常退出显式关闭并等待 worker 清理，异常中止由子进程 guard 同步调用同一固定入口兜底；失败与正常关闭都执行整体清理，确保后代不能脱离监管或阻断重启。清理失败形成 `sandbox_cleanup_failed` 并进入既有失败与重启预算路径，不得当作正常停止。普通 Agent 与 helper 均使用 `umask 0007`，共享 SQLite 主库及 WAL/SHM 必须保持专用共享组与组写权限，其他身份不可访问。安装与权限模型见 `docs/adr/0002-executor-sandbox.md`。

每种 Executor 使用独立 cgroup v2，CPU、内存、PID 限额均有集中默认值且必须为正。`memory.oom.group=1` 使内存超限由内核终止；Agent 观测 `memory.events.oom_kill` 增量，将调用形成 `executor_oom_killed` 确定失败，记录结构化日志并通过既有 uplink 上报 `oom_killed` 事件，重启预算仍按原规则生效。OOM 与清理失败同时发生时仍保留 OOM 事件，但终态必须为 `sandbox_cleanup_failed`，不得把未清空的 cgroup 按普通 OOM 失败处理。

helper 在私有 mount namespace 内把系统视图递归设为只读，仅将本 Executor 的工作目录和 quarantine 指定区 bind 为可写。其他路径（包括 `/tmp`）写入必须失败；Agent 所有的 `quarantine/snapshots/` 与 Executor 各自可写区互不重叠，快照树及其服务目录为 `0700`，快照文件为 `0600`，Executor 不负责生成或改写快照。沙箱准备、cgroup、挂载或降权任一步失败均拒绝启动，不存在调试关闭开关。真实 root 验证由 `just test-sandbox` 执行；未安装 helper 的环境必须明确跳过需要真实沙箱的 Agent 进程级 E2E，而不是绕过沙箱。

---

## 6. 第三类状态：SQLite 快照钩子 + 人工闸门

### 6.1 快照钩子（touches_data=1 动词的执行前强制步骤）

```
PRAGMA wal_checkpoint(TRUNCATE);
backup API / VACUUM INTO → quarantine/snapshots/<svc>/<ts>.db
记录 (size, WAL 帧数) 对账基线 —— checkpoint 后的确定性状态
snapshot_id + 对账基线写 journal before-image 行
```

快照由 Agent 直接使用 rusqlite 的 `VACUUM INTO` 生成，选型与崩溃边界见 `docs/adr/0004-sqlite-snapshot-hook.md`。checkpoint 返回的 busy、WAL 帧数与已 checkpoint 帧数必须全部为零，否则不得开始 `VACUUM INTO`。目标服务名从 `/svc/<svc>` 取得，源文件仅从 Agent 本地 `FOUETTES_AGENT_SQLITE_SOURCES` 映射读取，并以 no-follow 方式打开。

`VACUUM INTO` 只写服务目录内的隐藏临时文件；完成后先以 `wal_checkpoint(PASSIVE)` 复核生成期间没有并发 WAL 写入，再设置 `0600`、同步文件，以不覆盖既有文件的硬链接发布为 `<ULID>.db`，删除临时名并同步目录。`snapshots/` 与服务目录必须为 `0700`；quarantine 根目录保留供两个独立系统身份定位各自子目录的遍历权限，但快照树只对 Agent 可写。快照 ID 使用注入时钟与随机源生成的规范大写 ULID。

数据类 before-image 是封闭确定性 CBOR map：`{"snapshot_id": text, "size": uint, "wal_frames": uint}`；`size` 是快照完成后的源主库字节数，`wal_frames` 来自成功 TRUNCATE 的返回值，因而基线为零。服务路由的非数据类沿用空 CBOR map；绝对文件 target 的配置类保存 `{"config": bytes}`。快照已发布而 journal 尚未提交时发生崩溃，恢复会生成新 ID；未引用文件由 retention 清理，绝不把未落 journal 的快照冒充 before-image。快照前通过磁盘空间检查接口读取 quarantine 所在卷可用空间，低于配置水位立即以 `snapshot_low_disk_space` 持久化确定失败；检查发生在 checkpoint、归因表修改与 Executor 调用之前，probe 失败同样拒绝，均不得降级为警告。

### 6.2 回滚

回滚执行前必须先完成 §6.3 对账；目标必须与服务对应的本地 SQLite 源一致。对账放行后、任何服务或文件修改前，Agent 复核源状态并以 `BEGIN IMMEDIATE` 持有写锁直至 rename 完成；锁等待、状态或 data version 变化均失败关闭，并发写入必须重新批准。`snapshot-replace` 随后依次停止服务 → 快照原子替换 → 启动服务；`quarantine-restore` 使用同一闸门，任何其他恢复路径不得绕开对账。预检打开的快照描述符必须持续持有到替换完成，停服后不得按路径重开；retention 在回滚期间 unlink 快照路径时，恢复仍从已打开描述符读取。停机时长如实记入 result。逆操作已在注册表声明（§3.2 `inverse` NOT NULL）。

### 6.3 人工写入检测（MVP 基础版）

**机制**：checkpoint 后记录 `size + WAL 帧数`；回滚前置对账——当前值 vs journal 归因账应有的值，不一致 = 快照后存在非本框架写入 = 疑似人工写入 → 闸门打开。完整 hash 对账（xxhash64）**留 M1 增强**。

**为什么 MVP 用基础版不用 hash**：hash 路线依赖“checkpoint(TRUNCATE) 后主文件字节确定性”，而这受 SQLite 页空闲列表布局影响，未经实测不能保证。基础版的误报方向是安全的——它只可能错误拦截回滚，不可能错误覆盖人工数据；配合本节归因规则，基础版足以支撑 M0。hash 升级明确为 M1 增强项，届时完成字节确定性实测。

**归因规则**：数据服务的所有写必须走 adapter 动词，journal 有账；**账外任何文件变化都算人工写入**。adapter 合同硬性条款：无 verb 之外的写路径，由合同 + 评审 + probe 周期性对账巡检三重 enforcement 保证。误报方向安全——宁可错误拦截，不可错误覆盖数据。每个成功数据调用必须提交同事务 Intent 标记，并提供写前/写后 checkpoint 状态与同连接 data version；写前状态须等于快照基线，Agent 写后实测须等于 adapter 证明，两个 data version 相等才表示窗口内没有额外连接提交。缺少标记、缺少证明、版本变化或状态不匹配均不得形成成功归因；data version 不作为跨连接或全局提交计数。

数据类 before-image 与成功写后状态都写入带单调序号的 journal 对账事件；写后状态在成功执行后重新完成 `checkpoint(TRUNCATE)` 再测量，并与原始 result 字节在同一事务中提交。对账从指定快照事件之后选取同一服务的成功写，以最后一笔写后状态为预期，没有后续写时使用快照基线；执行失败、`uncertain` 及写后测量失败均不形成成功归因。写后测量失败不得缓存成功结果，对账证据缺失或当前状态测量失败不得判为 `clean`。基础版的 size/WAL 相等不证明字节一致，等长内容变化与 SQLite 页空闲列表布局属于其检测边界。

### 6.4 闸门形态

- manifest `rollback.approval` 默认 `human-if-data-written`。
- 触发 → goal 进入 `awaiting-approval`。
- 批准 = 运维密钥 Twrite `/goal/<id>/ctl/approve-rollback`，body 为空确定性 CBOR map，或带 `expected_intent_id: bytes(16)` 的封闭 map（紧急通道密钥亦可执行，记审计最高级标记）。Tasks 桥必须携带后者；Hub 在同一批准事务内重读并比较 original Intent，不匹配则拒绝且不分配 token、不写 journal。批准审计记录公开证书指纹、注入时间和完整 QID。
- 通知双通道：MCP MRTR（`input_required`）+ CLI/9P 常态可达。MRTR 由客户端桥轮询持久 status/events 后生成，Hub 不持有 MCP 会话、反向回调或第二份通知存储；批准动作始终是同一把密钥对同一个 qid 的同一次鉴权。
- 人员到 deadline 未批 → goal 标记为 `failed-unresolved`，**永不自动回滚滚过人工数据**。

Agent 以既有 `failure` 响应的 `human_approval_required` 稳定错误码打开闸门，不新增协议消息。一个 goal 同时至多有一个自动审批闸门；同一 original Intent 重放幂等，后续不同 original Intent 的同类失败响应仍须持久化；活跃闸门不得被独立 original 覆盖；当前已批准 continuation 因新并发写入可重开同一闸门，已完成闸门允许下一个串行补偿步骤重开；任何情况都不得产生第二个并行 continuation，该响应本身保持 `human_approval_required`。批准后 Hub 在同一 `BEGIN IMMEDIATE` goal 事务中完成 fencing token 分配、continuation 构造、状态迁移、批准审计、QID 递增和 continuation journal；continuation 使用新的 `intent_id`、幂等键与严格递增的 fencing token，保留原 deadline，并经现有 Intent 通道异步发送。重复批准复用同一 continuation 且不再次分配 token；已完成、失败终态与超时批准均不分配 token。已批准或已完成状态不会被 deadline 扫描改判。原失败 Intent 永远重报缓存失败，不得借批准重放原工作。编排中的 Goal 在 continuation 成功后仅将当前补偿步骤标记完成，由补偿游标继续下一步或写最终 `failed-rolled-back`，不得提前显示整体 `completed`。

### 6.5 快照 retention

每数据服务保留最近 3 份且年龄不超过 7 天的快照；超出最近 3 份与超过 7 天两个删除条件取并集，恰好 7 天仍保留。快照年龄与新旧顺序从规范大写 ULID 取得，不依赖可修改的文件 mtime。Agent 启动后立即清扫一次，随后按配置周期执行；每次先完整枚举与读取活动引用，再执行删除，删除成功与失败均以 service、snapshot_id 和原因记录结构化日志。

`before-image`、`executed`、`uncertain` journal 行引用的快照豁免删除；这些豁免是最新 3 份之外的额外保留。goal 在 P29 接线前没有到达 Agent 的完成通知，因此任何非空 `goal_id` 的 before-image 引用都保守视为活动引用，不根据单个 Intent 的 `result` 推断整个 goal 已完成；空 `goal_id` 的普通 `result` 可参与清理。活动基线解析失败时整轮不删除，绝不以证据缺失放行清理。

清扫器只枚举 `quarantine/snapshots/<svc>/<ULID>.db` 形式的普通非符号链接文件，忽略临时名、非法服务名、非规范 ULID、其他文件类型和链接目录。从 quarantine 根开始逐层以 `O_DIRECTORY | O_NOFOLLOW` 打开目录，枚举与最终 `unlinkat` 共享固定的 snapshots/service 目录描述符，不在删除前重新解析中间路径，也不接受任何 Intent 提供的删除路径。磁盘低水位时快照钩子拒绝执行——不具备快照能力的动词不准碰数据。

---

## 7. AI 接入

### 7.1 MCP 桥

- **无状态核心、无 initialize 握手、无 Session-Id**——与“权限随密钥、服务器无会话”同一设计哲学。stdio 为换行分隔 JSON-RPC，能力发现使用 `server/discover`；Tasks 遵循 `2026-07-28` 扩展契约。
- 只暴露 **4 个工具**：`walk / read / write / stat`。禁止把动词集镜像为 MCP 工具（双份契约）。`walk` 列举目录，`read` 将确定性 CBOR 转为 JSON，`stat` 返回合成属性；`write /goal/new` 的 body 是 YAML 文本，其他 ctl 的 body 是 JSON 值。输入在每个嵌套层级拒绝重复 JSON 键。
- 异步语义映射 **Tasks 扩展**：write 与 `/sys/last-accepted` 在同一 9P 连接上取得 `goal:<ULID>` 或 `intent:<hex>` 句柄并立即返回；`tasks/get` 实时读取对应 status/events。客户端未在请求 `_meta` 声明 `io.modelcontextprotocol/tasks` 时，write 在产生副作用前拒绝。
- Goal 的 `success` 与 Intent 的 `result` 映射 `completed`；Goal 失败终态与 Intent `failure / uncertain / rejected` 映射 `failed`；其他在途状态映射 `working`；`awaiting-approval` 映射 `input_required`。`tasks/cancel` 仅协作确认，不擅自修改 Goal。
- MRTR 使用空表单 `elicitation/create` 请求人工确认；只有 `tasks/update` 的 `action=accept` 才经原 9P client 携带 `expected_intent_id` 写 `/goal/<id>/ctl/approve-rollback`，decline/cancel 不改变 Hub 状态。Intent 句柄仅在 `approval_intent_id` 与自身一致时映射 `input_required` 或提交批准；sibling Intent 保留自身终态且不得批准该闸门。Hub 在批准事务内复核 expected original，拒绝换代后的旧批准。Hub 不建立到桥的反向连接。
- 工具 `_meta.ttlMs` 仅对 verb 目录清单给非零缓存提示，status 与任务结果为 0；**不得缓存 status**。Tasks 的 `ttlMs` 表示句柄保留期，与目录缓存提示不是同一语义。
- 桥位于客户端侧，enforcement 不进入 MCP 层——MCP 仅提供访问入口，真正的访问控制在 qid 与权限校验。桥配置集中在 `FOUETTES_BRIDGE_*`，mTLS 只使用 TLS 1.3 与客户端证书。

### 7.2 注册表即提示词（单一事实源，两个投影）

- 投影一：9P 命名空间（enforcement + 运行时发现）。
- 投影二：`fouettes render-prompt --class prod` 从注册表同一批行渲染动词卡片，随注册表同 commit 发布，CI 中 diff。提示词是构建产物，不是手写文档。每个 class 的完整输出提交为 `docs/prompts/<class>.md`；`just ci` 用 `examples/verbs.json` 注册临时库，逐 class 重新渲染并逐字节比较，同时拒绝缺失或多余的卡片文件。卡片包含 verb、applies_to、参数 schema 摘要、前置条件、inverse、timeout_ms、policy_default、幂等性与目录清单 `ttlMs=30000` 提示；status 和任务结果仍为 0。
- 外部证据：命名空间隔离研究（31 攻击、3 模型、372 运行）0% 攻击成功率、较 JSON Schema 省 83.5% token、文件系统语义使 schema 投毒从模型依赖降为实现可验证；LLM 无需显式 schema 即可推断文件系统工具用法。

### 7.3 Skill（操作准则）

1. 写服务 ctl 文件就是发命令（write 接受 JSON）；读服务 ctl 文件查看公开定义（返回 `request_schema`、前置条件、逆操作）。`/goal/new` 写 manifest YAML 文本，批准 ctl 仍为只写入口。
2. 写完后使用返回的 taskId 调用 `tasks/get` 读取实时结果，不要在 write 上等待；Goal 也可直接读取 `/goal/<id>/status`，独立 Intent 可读取 `/intent/<id>/status`。
3. 动词只能通过目录列举发现；不要构造不存在的路径。

对不存在路径的写入在 qid、视图或注册表校验阶段拒绝。独立外部 ctl 没有 Goal 关联，不扣任何 Goal 的 `max-actions`；Goal 内未注册动词也在预算预扣前拒绝。只有进入 Goal 派发的 Intent 才按 §4.3 固定消耗一步且失败不退还；操作准则用于减少无效请求，不能虚构未知路径的预算账目。

发布时由 `scripts/package-skill-context.sh <class> <output.tar.gz>` 将操作准则与同一注册表即时 `render-prompt` 的卡片打入一个确定性发布包；skill 本身不得复制注册表数据，包内卡片路径固定为 `fouettes-ops/references/verbs.md`。

### 7.4 JSON/CBOR 边界

- 模型侧 **JSON**，结构化输出/约束解码硬校验，`additionalProperties: false`——未定义字段直接拒绝。
- 桥接层“解析 → 按 schema 定型 → **确定性 CBOR 编码**（RFC 8949）”：键序/空格/`1` vs `1.0` 永不进入账本；重复键拒绝。
- **不用 JCS**：JCS 只是 JSON 的规范化约定，转出来还要再编码 CBOR；这里要求“账本字节 = 线上字节”，由 hub 固定键序直接生成 CBOR 一步到位，少一层转码少一层非确定性风险。
- 9P 线上 body = CBOR；**审计 hash 基于 CBOR 字节**。
- 三层保证：约束解码保语法、schema 校验保语义、**qid 不存在保业务**（防止工具选择幻觉的主要手段）。

**桥接边界与定型规则**：外部 ctl Twrite 的 body 是一个完整 UTF-8 JSON 值；Hub 在视图鉴权和注册表查询后，以该动词的 `request_schema` 完成定型并直接编码为确定性 CBOR。Goal 内部 planner、`execute_internal`、Intent 与 journal 不接收 JSON。`Rwrite(count)` 统计客户端提交的原始 JSON 字节数，Intent `args` 保存转换后的 CBOR；approve-rollback 的空 map 与可选 `expected_intent_id` 同样经此路径定型。

JSON object 在任意嵌套层级都按**解码后的键字符串**拒绝重复键，包括 `"a"` 与 `"\u0061"` 的冲突。数字先保留原始 token，再按下表定型；整数判定不经过 f64，避免大整数先舍入再进入账本。所有浮点结果必须是有限 f64，NaN、Infinity 与溢出均拒绝。

| schema 类型 | 接受的 JSON 输入与 CBOR 结果 | 拒绝边界 |
| --- | --- | --- |
| `any` | null/bool/text/array/object 原样递归；无小数/指数的 number 定型为 CBOR int，其余定型为 float | 整数超出 CBOR int 范围、浮点非有限、重复键 |
| `uint` | 数学值为整数的 number（含 `1.0`、`1e3`），范围为 `0..=2^64-1`，编码 major type 0 | 负数、小数、越界、非 number |
| `int` | 数学值为整数的 number，范围为 `-2^64..=2^64-1`，按符号编码 major type 0/1；`-0` 归一为 0 | 小数、越界、非 number |
| `number` | 无小数/指数的 number 定型为 int，其余定型为有限 f64 float | int 越界、float 非有限、非 number |
| `float` | 任意可表示为有限 f64 的 number，整数写法也转为 float | 非有限、非 number |
| `text` | JSON string → UTF-8 text | 其他类型；不隐式转换 bytes |
| `bytes` | 恰好一个字段的 `{"$bytes":"<hex>"}`，hex 为偶数个十六进制数字，大小写均可 | 普通 string、额外字段、奇数长度、非 hex |
| `bool` | `true` / `false` | 其他类型 |
| `null` | `null` | 其他类型 |
| 封闭 record map | JSON object；每个 schema 字段必须出现且只出现一次，字段值递归定型 | 缺字段、`additionalProperties` 未定义字段、非文本 schema 键 |
| tuple（CBOR array schema） | JSON array，长度完全相同，按下标递归定型 | 长度不符或任一元素不符 |
| `{"array": schema}` | 任意长度 JSON array，所有元素按同一 schema 定型 | 非 array 或任一元素不符 |
| `{"choice":[...]}` | 按 schema 声明顺序取第一个可成功定型的选项 | 空 choice 为非法 schema；全部不匹配则拒绝 |
| `{"const": value}` 及其他字面量 | JSON 值按字面量类型定型后必须完全相等；整数字面量接受 `1.0` 等等价写法 | tag、undefined、simple、非文本键 map 等无 JSON 表示的字面量，以及值不相等 |

schema 在参数定型或匹配前独立递归校验全部分支；未被输入选中的空 choice、非文本 record 键等非法结构同样拒绝，不得借后续 `any` 分支隐藏。

桥接不生成规范 JSON，也不经过 JCS；对象键序、空白和等价整数写法不会进入 CBOR 字节。审计 `args`/`result` hash 固定为对相应确定性 CBOR 字节计算的 **SHA-256**，存储 32 字节原始 digest，十六进制仅用于展示；具体审计列由 P41 落表。approve-rollback 的 schema 是空 map 与 `{expected_intent_id: bytes}` 的封闭 choice；外部写 `{}` 保持兼容，Tasks 桥写 `{"expected_intent_id":{"$bytes":"<hex>"}}`，内部保存对应确定性 CBOR。

### 7.5 预算五件套

`max-actions / max-replans / deadline / replan-cooldown / plan-commit-window`。后两项防止 planning churn，单位为**步**；默认值由 playbook 声明、goal 只能收窄。框架运行时强制执行，不暴露为可选参数。

---

## 8. 安全与审计

- 四类密钥（审计/运维/开发/紧急通道）+ 节点 class 二次验签。M0 仅发放运维、开发两把。
- 密钥不授予动词级权限，不存在允许任意 shell 执行的密钥。
- mTLS 即连接层鉴权：证书即密钥，Attach 时计算视图，连接即状态。
- 动词注册使用 Ed25519。签名载荷是确定性 CBOR map，包含 `name / node_classes / applies_to / request_schema / preconditions / inverse / touches_data / snapshot_hook / timeout_ms / policy_default / idempotent / reviewers / registered_at`，只排除 `signature` 自身；`snapshot_hook` 缺失编码为 null。所有数值字段先通过非负 u64 范围校验，越界返回注册错误，不进入签名编码或验签。
- `reviewers` 是逗号分隔的证书身份集合，同一签名由至少一名 reviewer 验证通过即可；对应证书必须由 enrollment CA 签发、通过路径与有效期校验且不在静态吊销列表中。M0 不定义多签阈值。验签只读取服务端公开证书，不加载 reviewer 私钥。
- `fouettes-ca` 提供 `init-ca / issue / revoke`；Rust 共享 PKI 库同时提供 PEM 加载和仅 TLS 1.3、强制客户端证书的 `rustls` 出向配置，供 Agent 连接模块复用。
- **审计边界**：可复现的是**执行面**——意图、参数、结果、journal、补偿链。模型行为本身不可按比特复现（temp=0 亦然：浮点运算不满足结合律、batching、并列 logit）。审计记录的是“模型在当时的决策内容”，不承诺“模型的必然决策”。replay 仅对执行面承诺。
- 审计格式：path 与 qid 并排存储、追加式、预留 `prev_hash`、外部锚定插件化。`severity` 采用 BEAM logger 级别顺序，最高级为 `emergency`；uncertain 事件必须使用该级别，并与终态响应在同一事务落账。

---

## 9. M0 范围与出口标准

**范围**：单 hub+agent 同机（loopback TCP 真实协议）；无状态服务管理；SQLite 适配器（快照钩子+人工闸门）；goal manifest v2（M0 启用矩阵，见 §4.2）；审计 v1；两把密钥（运维/开发）；MCP 桥 v1（4 工具+Tasks）；注册表提示词卡片；skill v1；quarantine+snapshot retention。

**出口标准**：

1. 人员下发 manifest，AI 完成 deploy/heal，探活验证，失败自动回滚（含第三类状态走闸门流程）。
2. 全程审计可查：`fouettes goal show` 渲染完整决策与执行链。
3. 两把密钥视图隔离；audit v1 可查。
4. MCP 薄桥 + 操作准则 skill + 注册表卡片跑通。
5. 预算五件套超限即判失败并补偿，有测试。
6. 崩溃注入：agent 在 executed 前后各崩一次，journal 恢复路径表现符合 §5.1（幂等返回缓存 / 非幂等升级人工）。
7. 预留字段拒绝可测：提交含 canary / `delivery: queue` / 百分比 abort 的 manifest，收到 Rerror 且 audit 留痕。

**明确不进 M0**：多节点/saga/canary、intent 投递队列（MQTT）、入网 provider、紧急通道密钥、Windows 节点、hash 对账（M1 增强）、安全攻击语料回归集（延后至 M2 前补充渗透测试）。
