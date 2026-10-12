# ADR-0005: 客户端侧无状态 MCP 桥与受理标识投影

- 状态：已接受
- 日期：2026-11-29
- 决策人：nighthecate

## 背景

MCP 桥需要把 `Rwrite` 的“已受理”映射为可轮询任务，但标准 9P2000.L `Rwrite` 只返回字节数。并发提交时，按最新 Goal 或相同请求内容猜测标识都会关联错误工作。独立 ctl Intent 原先也没有 status/events 投影。桥还必须保持无 initialize 握手态、无 Session-Id、零鉴权逻辑，且不得缓存 status。

## 决策

采用 **Rust** 实现 `mcp-bridge/`。共享阻塞式 9P client 位于 `cli` library，复用 `fouettes-proto` 的 QID/CBOR 与 `pki` 的 TLS 1.3 mTLS；MCP stdio 使用换行分隔 JSON-RPC，按 `2026-07-28` Tasks 与 Multi Round-Trip 契约提供 `server/discover`、四个固定工具、`tasks/get`、`tasks/update` 和协作式 `tasks/cancel`，不实现 initialize 或 Session-Id。

Hub 保持协议与鉴权边界不变，增加两个只读投影：

- `/sys/last-accepted` 是连接本地的最近一次成功受理回执，包含 `goal_id`、`intent_id`、`path`；每次写入先清空，成功后才填入。它只关联同一顺序 9P 连接上的一次 `Rwrite`，不保存执行状态。
- `/intent/<32位小写hex>/status|events` 从既有 journal、response 与 audit 实时投影独立 Intent 生命周期。`intent.rejected` 追加审计但不写终态响应表。

桥在 write 后立即读取回执并返回 `goal:<ULID>` 或 `intent:<hex>` 句柄；`tasks/get` 每次建立新连接读取实时 status/events。Goal 的 `awaiting-approval` 映射为 `input_required`，MRTR 的 `elicitation/create` 空表单只用于确认；只有 `action=accept` 且当前 `approval_intent_id` 与句柄一致时，才通过原 9P client 携带 `expected_intent_id` 写 `/goal/<id>/ctl/approve-rollback`。Hub 在同一批准事务内再次比较 expected original，防止闸门换代后旧请求误批新闸门。Hub 不持有 MCP 会话，也不设反向通知回调，原 ApprovalNotifier 空 MRTR 桩由这一真实轮询通道取代。

工具结果的 `_meta.ttlMs` 只给 verb 目录清单非零缓存提示；status 与任务结果固定为 0。Tasks 自身的 `ttlMs` 仅表示任务保留期，不作为缓存许可。

## 后果

- 正面：不改变标准 `Rwrite` 线上形状；无桥内任务表或会话状态；并发提交不会靠时间或内容猜测归属；独立 ctl 与 Goal 使用同一 Tasks 生命周期；批准继续经过 Hub 原 qid、视图与密钥鉴权。
- 负面：9P 连接增加一项易失回执状态，且命名空间增加 Intent 投影；每次轮询建立新 mTLS 连接，以连接成本换取无状态与 freshness；Goal 转冷后任务句柄超出热投影保留期。
- 放弃：扩展 Rwrite 私有返回字段、在桥内持久化任务表、Hub 向桥反向推送通知、按最新 Goal 或相同请求内容匹配。这些方案分别破坏标准客户端兼容性、无状态边界或关联正确性。

## 参考

- `docs/fouettes-spec.md` §3.1、§6.4、§7.1、§7.3
- MCP Tasks 扩展：<https://github.com/modelcontextprotocol/ext-tasks/tree/main/schema/2026-07-28>
- MCP 协议：<https://modelcontextprotocol.io/specification/2026-07-28>
