# M0 运维手册

## 1. 部署边界

M0 拓扑是单 Hub、单 Agent，同机但经 loopback TCP 和 mTLS 运行真实 Intent 协议。Agent 是唯一直接部署到节点的组件；Executor 只能由 Agent 经强制沙箱启动。9P 与 Intent 监听分离，默认分别绑定 `5640` 和仅 loopback 的 `5641`。

普通 Agent 使用 `fouettes-agent` 非 root 账户，Executor 使用独立的 `fouettes-exec` 非 root 账户。生产安装需要 Linux、cgroup v2、sudo、systemd 和支持递归 `mount_setattr` 的内核。安装与权限边界见 `docs/adr/0002-executor-sandbox.md` 和 `docs/adr/0003-builtin-rollback.md`。

```sh
cargo build --release
sudo scripts/install-agent.sh
```

安装脚本会创建系统账户、固定 sudoers 规则和 systemd unit，并安装 root 所有的 `/usr/local/bin/fouettes-agent`。启动服务前必须替换示例证书路径、配置 `FOUETTES_AGENT_EXECUTORS`，并核对 `/etc/fouettes/agent.env` 中的绝对路径。不能用 root 直接运行普通 Agent，也不能增加关闭沙箱的配置。

## 2. 密钥发放与吊销

CA 私钥只能留在受控 CA 主机。每个身份只取得自己的证书和私钥；私钥不得写入源码、夹具、日志或错误消息。私钥目录为 `0700`，私钥文件为 `0600`。M0 只签发 `operations` 和 `development`，不能签发预留类别。

```sh
cargo build -p fouettes-pki
install -d -m 0700 /etc/fouettes/pki

target/debug/fouettes-ca init-ca \
  --out-dir /etc/fouettes/pki

target/debug/fouettes-ca issue \
  --ca-cert /etc/fouettes/pki/ca-cert.pem \
  --ca-key /etc/fouettes/pki/ca-key.pem \
  --identity operations-key \
  --key-class operations \
  --node-class people \
  --out-dir /etc/fouettes/pki

target/debug/fouettes-ca issue \
  --ca-cert /etc/fouettes/pki/ca-cert.pem \
  --ca-key /etc/fouettes/pki/ca-key.pem \
  --identity development-key \
  --key-class development \
  --node-class people \
  --out-dir /etc/fouettes/pki
```

节点证书使用 `development` key class，`--identity` 是持久节点名，`--node-class` 必须与注册表可见类别一致。Hub 服务端证书的身份和 DNS SAN 必须与客户端连接主机名一致。证书续发后，同名节点仍受持久 DER SHA-256 指纹和 node class 一致性检查约束；更换节点证书须按受控身份变更流程处理，不能直接冒充旧身份。

吊销把证书序列号加入静态文本列表：

```sh
target/debug/fouettes-ca revoke \
  --certificate /etc/fouettes/pki/development-key-cert.pem \
  --revocations /etc/fouettes/pki/revoked.txt
```

列表内容是小写十六进制序列号，每行一个。Hub 只在启动时加载，修改后必须重启 Hub；重启前旧连接和既有进程不会因编辑文件而自动消失。9P 与 Agent 均只使用 TLS 1.3，且没有跳过证书校验的开关。

## 3. Hub 配置与启动

Hub 必须同时提供以下非空文件路径；缺失任一文件都拒绝启动：

| 配置 | 用途 |
| --- | --- |
| `FOUETTES_HUB_TLS_CA_CERT` | enrollment CA 公开证书 |
| `FOUETTES_HUB_TLS_SERVER_CERT` | Hub 服务端证书 |
| `FOUETTES_HUB_TLS_SERVER_KEY` | Hub 服务端私钥 |
| `FOUETTES_HUB_TLS_REVOCATIONS` | 静态吊销列表 |

运行账户对私钥仅有必需读权限；配置目录按 `0700` 管理。其他主要配置：

| 配置 | 默认值与要求 |
| --- | --- |
| `FOUETTES_HUB_DB_PATH` | `fouettes-hub.db`；使用独立 SQLite 文件并预留 WAL/SHM 空间 |
| `FOUETTES_HUB_9P_PORT` | `5640`；人员访问入口 |
| `FOUETTES_HUB_INTENT_PORT` | `5641`；仅 loopback |
| `FOUETTES_HUB_PLAYBOOK_PATH` | 默认为空；自动推进 Goal 时必须配置受信 JSON playbook |
| `FOUETTES_HUB_REVIEWER_CERT_DIR` | 注册验签使用的公开 reviewer 证书目录 |

服务端本地 playbook 决定已接受 Goal 的普通动作。缺省空配置不会自动建立编排游标；已配置 playbook 缺少目标键会失败关闭。首次派发后计划已持久化，修改文件不会重写已接受 Goal。

注册动词使用 `scripts/register-verbs.sh`。签名私钥只通过服务端环境变量 `FOUETTES_REVIEWER_PRIVATE_KEY` 提供给注册命令；Hub 验签只读取公开证书和吊销列表。数据库迁移前应先备份 Hub SQLite 文件及其 WAL。

## 4. Agent、数据服务与磁盘水位

`config/agent.env.example` 是集中配置模板。重点核对：

- `FOUETTES_AGENT_JOURNAL_PATH` 默认 `fouettes-agent.db`，必须与 Hub 数据库是不同文件；WAL 使用 `synchronous=FULL`。
- `FOUETTES_AGENT_SQLITE_SOURCES` 是服务名到本机绝对路径的 JSON object。Intent 不下发宿主机源路径；缺少映射时快照失败且 Executor 不执行。
- `FOUETTES_AGENT_EXECUTORS` 的 `program/args` 不经过 shell，name 唯一、verb 非空且全局唯一，并不得占用五个内置回滚名称。
- 沙箱 CPU、内存和 PID 限额必须为正；工作区、快照树和 Executor 可写 quarantine 子树不得重叠。

`FOUETTES_AGENT_SNAPSHOT_MIN_FREE_BYTES` 默认 `268435456` 字节（256 MiB）。Agent 在 checkpoint、归因表修改和 Executor 调用之前检查 quarantine 所在卷的可用空间；低于水位或探测失败时，以 `snapshot_low_disk_space` 或相应探测错误持久化确定失败，不能降级为警告。恰好等于水位允许执行。

该固定水位不替代容量规划。`VACUUM INTO` 需要容纳一份完整数据库快照，运维还应按源库大小、写入速率和快照保留量预留额外空间。快照目录与服务目录为 `0700`，快照文件为 `0600`。

每服务保留最新 3 份，并删除超过 7 天的快照；数量超限与 TTL 过期取并集，恰好 7 天仍保留。活动 before-image、`executed`、`uncertain` 和未完成 Goal 的引用额外豁免。Agent 启动后立即清扫，之后按 `FOUETTES_AGENT_SNAPSHOT_SWEEP_INTERVAL_MS` 执行，默认 `3600000` 毫秒。活动引用解析失败会中止整轮删除，不会放行清理。

## 5. Linux 挂载与 `cache=none`

人员访问的已验证路径是自带 `fouettes` CLI；MCP 桥也构建在同一 9P client 上。只有部署了受信的 mTLS 到内核传输桥时，才配置 Linux 内核 9P 挂载，不能用明文内核连接冒充 mTLS 成功。

所有挂载必须显式使用：

```text
version=9p2000.L,cache=none
```

`cache=none` 是正确性要求，不是性能调优。内核属性或内容缓存可能使 `status`、events、目录注册变化和批准状态不可见。其代价是读取、stat 和目录刷新更频繁地访问 Hub，增加网络往返、Hub CPU 与 SQLite 查询压力；不能通过改用 `cache=loose`、页缓存或客户端缓存恢复性能。只有 verb 目录清单允许使用协议声明的 TTL 提示，status 与任务结果缓存时间固定为 0。

Windows 人员访问走自带 CLI；Windows 节点不属于 M0。

## 6. 日常检查与恢复

```sh
fouettes verbs list --json
fouettes goal show <goal-id>
fouettes goal show <goal-id> --json
```

`goal show` 通过 `FOUETTES_HUB_DB_PATH` 对既有数据库做只读 SQL 快照渲染，不依赖 Hub 在线或热命名空间；缺失数据库会报错，不会创建空库。Goal 完结满 7 天后退出热视图，审计仍保留。

`awaiting-approval` 表示自动工作已停止。批准前核对 `approval_intent_id`、Goal、Intent、快照和疑似人工写入原因；只有确认允许覆盖时才写对应 approve-rollback ctl。批准后仍会对账并持有 SQLite 写锁，新的并发写入会要求重新批准。审批超时进入 `failed-unresolved`，不会自动滚过人工数据。`uncertain` 同样需要人工审查，没有自动清除路径。

节点上执行质量门：

```sh
just ci
just test-sandbox
just e2e
```

`just ci` 不执行真实 root/cgroup 用例；`just test-sandbox` 必须在受控特权环境实际运行 ignored 用例。真实拓扑 E2E 需要安装固定 helper 和 cgroup 委托，不能把环境不满足导致的 skip 计作通过。
