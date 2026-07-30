# Executor stdio 帧协议 v1

本文是 agent 与 executor 子进程之间的唯一线上契约。实现语言不限；所有消息使用 `docs/cbor-determinism.md` 定义的确定性 CBOR。协议只允许 `register / invoke / progress / result / health` 五种消息，不允许新增隐式确认、 ping/pong 或其他消息类型。

## 1. 帧格式

```text
+-------------------------------+----------------------------------+
| body_length: u32, big-endian  | body: deterministic CBOR, bytes  |
| 4 bytes                       | body_length bytes                |
+-------------------------------+----------------------------------+
```

- `body_length` 不包含四字节前缀；上限为 **1 MiB = 1,048,576 字节**，包含上限值。
- body 必须恰好包含一个 CBOR map；空 body、截断 body、尾随字节均非法。
- 接收端必须先读取并校验长度，再分配 body 缓冲区。超长帧不得通过读取并丢弃来重新同步，必须拒绝并关闭通道。
- 帧层不解释 `args`、`output` 中的 CBOR 字节；它们是上层动词载荷，不由本协议重新编码。
- 读端必须支持任意半包与粘包；一次流读取不等于一帧。写端必须串行写完整帧，不得交错写入两个帧。
- 长度前缀之后的 EOF、body 中途 EOF、读写错误均使通道不可继续同步；调用方应关闭通道，不得从下一个疑似前缀恢复。

## 2. 公共规则

每个消息 map 都必须包含：

| 字段 | 类型 | 规则 |
| --- | --- | --- |
| `protocol_version` | `uint` | 当前唯一合法值为 `1`；其他值拒绝，不做隐式降级或协商 |
| `type` | `text` | `register / invoke / progress / result / health` 之一 |

所有字段均为必需字段，除非下文明确按 `status` 选择载荷。缺失字段、未知字段、非文本字段名、错误 CBOR 类型、重复键、非最短编码、非规范键序、indefinite-length 编码均拒绝。协议错误不得被转换为成功的动词结果。

`intent_id` 是 16 字节二进制 ULID，用于关联一次 `invoke` 的 `progress` 与 `result`。executor 不生成意图，不推断缺失关联，也不复用其他意图的标识。

### 2.1 CDDL

```cddl
executor-message = register / invoke / progress / result / health

register = {
  protocol_version: 1,
  type: "register",
  executor: text,
  executor_version: text,
  verbs: [+ text]
}

invoke = {
  protocol_version: 1,
  type: "invoke",
  intent_id: bytes .size 16,
  verb: text,
  target: text,
  args: bytes,
  deadline: uint
}

progress = {
  protocol_version: 1,
  type: "progress",
  intent_id: bytes .size 16,
  percent: 0..100,
  message: text
}

result = successful-result / failed-result

successful-result = {
  protocol_version: 1,
  type: "result",
  intent_id: bytes .size 16,
  status: "success",
  output: bytes,
  ? data_write_proof: data-write-proof
}

data-write-proof = {
  before_size: uint,
  before_wal_frames: 0,
  before_data_version: uint,
  after_size: uint,
  after_wal_frames: 0,
  after_data_version: uint
}

failed-result = {
  protocol_version: 1,
  type: "result",
  intent_id: bytes .size 16,
  status: "failure",
  error: execution-error
}

execution-error = {
  code: text,
  message: text
}

health = {
  protocol_version: 1,
  type: "health",
  status: "ok" / "unhealthy",
  message: text
}
```

## 3. 字段语义

### 3.1 `register`（executor → agent）

- `executor`：executor 种类的稳定名称，非空，例如 `gleam-ref`。
- `executor_version`：实现版本，非空；只用于兼容诊断与监管，不参与协议版本协商。
- `verbs`：该实例可处理的动词名，至少一项；每项非空且数组内不得重复。数组顺序原样保留。

### 3.2 `invoke`（agent → executor）

- `verb`：非空注册动词名；必须在已接受的 `register.verbs` 中。
- `target`：非空规范目标文本，例如 `/svc/web`。
- `args`：动词参数的原始 CBOR 字节，可为空字节串；本层保持不透明。
- `deadline`：Unix epoch 毫秒表示的绝对截止时间。时钟与超时处理由 agent 注入，本协议不读取系统时钟。

### 3.3 `progress`（executor → agent）

- `percent`：0–100 的整数进度，不编码为浮点数。
- `message`：非机密的进度说明，可为空文本。
- 进度只是观测信息，不是终态；同一个 `intent_id` 可产生多条进度，终态只能由一条 `result` 表示。

### 3.4 `result`（executor → agent）

- 成功时 `status = "success"`，必须携带 `output`，可携带 `data_write_proof`；touches_data 成功必须携带证明，非数据成功不得携带。`output` 是动词结果的原始 CBOR 字节，可为空字节串。
- `data_write_proof` 的写前/写后状态均在完整 `wal_checkpoint(TRUNCATE)` 后测量，WAL 帧数固定为零。adapter 在同一连接读取两个 data version；二者相等才表示该窗口没有其他连接提交。写前 `(size, wal_frames)` 必须等于 Agent 快照基线，写后状态必须等于 Agent 写后实测。adapter 还必须将当前 16 字节 `intent_id` 与数据修改在同一事务写入 `_fouettes_write_attribution(intent_id)`；Agent 对标记和全部证明字段重新校验，缺失或不一致不形成成功归因。
- 失败时 `status = "failure"`，必须且只能携带 `error`；`error.code` 非空，`error.message` 可为空。
- `code` 与 `message` 是非机密结构化诊断，不得包含凭据、密钥材料、受保护配置或其他秘密。
- `result` 只表示 executor 已报告的执行终态；agent 是否接受、如何持久化或如何上报由 agent 的 journal 语义决定。

### 3.5 `health`（executor → agent）

- executor 按 supervisor 要求的周期主动发送；agent 不发送健康请求，也不存在单独的 pong 消息。
- `status = "ok"` 表示实例仍可接受或继续工作；`"unhealthy"` 表示实例报告自身不可继续正常工作。
- `message` 是非机密诊断，可为空文本。存活以帧是否在健康窗口内到达为准，消息中不携带时间戳。

## 4. 注册握手

1. agent 启动子进程并接管 stdin/stdout；此时尚未接受任何动词调用。
2. executor 的第一条消息必须是合法 `register`，且只能发送到 stdout；agent 在此之前不得发送 `invoke`。
3. agent 校验确定性 CBOR、完整字段、`protocol_version == 1`、非空名称及唯一非空动词列表。
4. **接受路径**：校验通过即注册成功。本协议没有第六条确认消息；agent 后续可向该实例发送 `invoke`，executor 可发送 `progress / result / health`。
5. **拒绝路径**：首帧不是 `register`、握手超时或任一校验失败，均为注册失败。agent 关闭 stdio 通道并交由 supervisor 终止实例；不得发送 `invoke`，不得把失败注册视为可运行实例。

握手等待必须有界，但具体超时时长属于 supervisor 配置，不在帧读取函数中硬编码。

## 5. 错误与超时语义

- **协议错误**：非法帧、非法 CBOR、未知消息、未知或缺失字段、错误类型、版本不符、状态与载荷不匹配。接收方拒绝消息并关闭通道；不得忽略非法字段继续执行。
- **执行失败**：已合法注册的 executor 对某个 `invoke` 返回 `result.status = "failure"`。这与协议错误不同，不得混用。
- **调用超时**：`deadline` 到期后，agent 将该调用按失败处理并通知 supervisor 执行终止序列；迟到的 `progress/result` 不得把该调用改判为成功。帧层本身不启动计时器。
- **健康超时**：健康窗口内没有合法 `health`，或收到 `"unhealthy"`，agent 将实例交给 supervisor 按不可用处理。具体窗口、重启与退避策略不属于本协议实现。
- **部分写入**：写函数报错后流上可能已有半帧；调用方必须关闭通道，不得直接重试拼接另一帧。
- Rust 异步读写辅助函数不内置超时、不重试、不自动关闭进程；这些策略统一由调用方拥有。

## 6. Golden 向量

共享向量位于 `proto/test-vectors/executor/*.json`，字段约定与既有协议向量一致：`decoded` 为逻辑消息，`hex` 为不含四字节前缀的确定性 CBOR body。`intent_id` 在 JSON 中使用 ULID 文本，在线上固定为 16 字节；`args` 与 `output` 使用 `{"$bytes": "<hex>"}`。

| 文件 | 覆盖消息 |
| --- | --- |
| `register.json` | 合法注册握手 |
| `invoke.json` | 带 opaque 参数与绝对 deadline 的调用 |
| `progress.json` | 百分比进度 |
| `result-success.json` | 非数据成功结果 |
| `result-data-write-proof.json` | 带 SQLite 事务证明的数据成功结果 |
| `result-failure.json` | 结构化执行失败 |
| `health.json` | 健康上报 |

帧测试在上述 body 前添加大端长度前缀；共享向量不包含前缀，以便其他语言分别验证消息编码与帧边界。
