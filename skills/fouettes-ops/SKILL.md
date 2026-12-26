---
name: fouettes-ops
description: 通过 MCP 四工具发现动词、读取公开定义、异步提交命令并轮询实时结果。
---

# Fouettes 操作准则

## 输入边界

- 本文件只规定操作流程。动词名、适用目标、参数、前置条件、逆操作、超时和策略只能从随包的 `references/verbs.md` 以及实时目录读取；不得凭记忆补齐。
- 下列 JSON 都是 `tools/call` 的 `params`。`<node>`、`<verb>`、`<args>` 和 `<taskId>` 必须替换为本次发现或返回的值，不能当作字面量发送。
- 桥只提供 `walk / read / write / stat` 四个工具；`tasks/get` 是独立 JSON-RPC 方法，不是第五个工具。
  验证：[`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_01_four_tools_and_cache_hints_round_trip`。

## 准则一：读 ctl 看定义，写 ctl 才是提交命令

1. 先 `walk` 服务目录，再 `walk` 其 `ctl` 目录，从返回的 `entries` 选择动词。
2. 对选中的服务 ctl 调用 `read`。返回 `value.request_schema`（确定性 CBOR 字节的 `$bytes` 十六进制表示）、`value.preconditions` 和 `value.inverse`；可读参数摘要同时见随包卡片。
   验证：[`hub/test/ninep_read_path_test.gleam`](../../hub/test/ninep_read_path_test.gleam) `ctl_readdir_when_registry_changes_is_immediately_visible_test`；[`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_02_skill_checklist_deploy_reaches_terminal_result_without_stale_status`。
3. 可用 `stat` 核对当前条目。服务 ctl 的合成 mode 是 `0600`；这些展示位不代替服务端独立的读写鉴权。
   验证：[`hub/test/authz_view_test.gleam`](../../hub/test/authz_view_test.gleam) `authorize_when_mode_differs_enforces_read_and_write_independently_test`、`mode_when_entry_kind_differs_returns_only_synthetic_permissions_test`；[`hub/test/ninep_authz_test.gleam`](../../hub/test/ninep_authz_test.gleam) `read_when_service_ctl_is_read_write_returns_definition_and_allows_write_test`。
4. 服务 ctl 的 `write.body` 是一个 JSON 值，字段必须与该动词的封闭 schema 完全一致。`/goal/new` 是例外：其 `body` 是 manifest YAML 文本。
   验证：[`hub/test/twrite_pipeline_test.gleam`](../../hub/test/twrite_pipeline_test.gleam) `execute_when_external_json_is_typed_stores_canonical_cbor_test`、`execute_when_arguments_violate_schema_rejects_before_conditions_test`；[`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_03_goal_write_returns_durable_goal_handle`。

### 正确调用序列

```json
{"name":"walk","arguments":{"path":"/svc"}}
{"name":"walk","arguments":{"path":"/svc/<node>/ctl"}}
{"name":"read","arguments":{"path":"/svc/<node>/ctl/<verb>"}}
{"name":"stat","arguments":{"path":"/svc/<node>/ctl/<verb>"}}
```

写请求必须声明 Tasks 客户端能力；未声明时桥会在连接 Hub、产生副作用之前拒绝。

```json
{
  "name": "write",
  "arguments": {"path": "/svc/<node>/ctl/<verb>", "body": "<args>"},
  "_meta": {
    "io.modelcontextprotocol/clientCapabilities": {
      "extensions": {"io.modelcontextprotocol/tasks": {}}
    }
  }
}
```

验证：[`mcp-bridge/src/server.rs`](../../mcp-bridge/src/server.rs) `write_when_tasks_capability_is_missing_rejects_before_connecting`；[`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_02_skill_checklist_deploy_reaches_terminal_result_without_stale_status`。

### 错误示例

- 不读定义，直接给猜测的 `/svc/<node>/ctl/<verb>` 写入猜测参数。
- 把 `read` 返回的 `$bytes` 十六进制包装当作 JSON 参数 schema 原样提交；应使用随包卡片中的参数摘要构造 `body`。
- 服务 ctl 使用 YAML 文本，或对 `/goal/new` 使用 JSON 对象代替 manifest YAML 文本。

## 准则二：write 只确认受理，用 taskId 获取实时结果

- `write` 成功返回 `resultType: "task"`、`taskId` 和初始 `status: "working"`；这不表示执行已经成功，禁止把该回执当作 deploy 完成证据。
  验证：[`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_02_skill_checklist_deploy_reaches_terminal_result_without_stale_status`。
- 保存返回的完整 `taskId`，以它为参数调用 `tasks/get`：

```json
{"taskId":"<taskId>"}
```

- `working` 表示仍在途，应继续轮询；`completed` 才表示成功终态；`failed` 表示失败终态；`input_required` 表示需要人工处理，不能当作成功或自动继续。
  验证：[`mcp-bridge/src/task.rs`](../../mcp-bridge/src/task.rs) `lifecycle_when_goal_requires_approval_takes_precedence`、`lifecycle_when_intent_is_terminal_maps_result_and_failure`；[`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_02_skill_checklist_deploy_reaches_terminal_result_without_stale_status`、`test_04_mrtr_input_required_and_accept_use_existing_approval_control`。
- Goal 句柄形如 `goal:<ULID>`，也可 `read` `/goal/<ULID>/status`；独立 Intent 句柄形如 `intent:<hex>`，也可 `read` `/intent/<hex>/status`。status 的 `read` 工具结果使用 `_meta.ttlMs = 0`，不得缓存；Tasks 顶层 `ttlMs` 仅表示句柄保留期，不是结果缓存许可。
  验证：[`mcp-bridge/src/task.rs`](../../mcp-bridge/src/task.rs) `task_id_when_round_tripped_preserves_kind_and_paths`；[`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_01_four_tools_and_cache_hints_round_trip`、`test_02_skill_checklist_deploy_reaches_terminal_result_without_stale_status`、`test_03_goal_write_returns_durable_goal_handle`。

### Goal deploy 提交示例

```json
{
  "name": "write",
  "arguments": {
    "path": "/goal/new",
    "body": "goal: deploy\ntarget: { svc: <node>, nodes: { selector: {} } }\nsuccess: []\n"
  },
  "_meta": {
    "io.modelcontextprotocol/clientCapabilities": {
      "extensions": {"io.modelcontextprotocol/tasks": {}}
    }
  }
}
```

随后必须对返回的 `goal:<ULID>` 调用 `tasks/get`，或读取对应 Goal status；仅凭上述写入回执不能宣称 Goal deploy 已完成。
验证：[`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_03_goal_write_returns_durable_goal_handle`。

## 准则三：只通过目录列举发现动词

- 动词发现必须从 `/svc` 开始逐层 `walk`，只使用实际返回的名称。卡片用于理解已发现动词，不授权构造一个目录中不存在的路径。
- 未列出或不存在的 ctl 会被拒绝；此类外部写入不会产生任务句柄，也不会新增 Intent journal 或 Goal 预算记录。
  验证：[`hub/test/namespace_projection_test.gleam`](../../hub/test/namespace_projection_test.gleam) `read_directory_when_target_is_file_returns_not_directory_test`；[`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_05_unlisted_control_write_rejects_without_journal_or_budget_entries`。

### 正确与错误发现方式

```text
正确：walk /svc → walk /svc/<node>/ctl → 从 entries 选择 → read 定义 → write。
错误：根据动词命名习惯拼接 ctl 路径，收到不存在错误后继续换名猜测。
正确：任务仍在途时重新 tasks/get。
错误：缓存一次 status，或对 write 回执同步等待远端执行结果。
```

## 预算感知：先列举，再写

- `max-actions` 是 Goal 的运行时动作预算。每个已进入 Goal 派发的 Intent 固定预扣一步；`ack` 保持在途，终态响应负责结算，重复终态响应不重复计数。
  验证：[`hub/test/goal_budget_test.gleam`](../../hub/test/goal_budget_test.gleam) `terminal_responses_when_replayed_preserve_accounting_balance_test`。
- 已派发动作失败或发送失败不会退还这一步；超限会触发 Goal 干预，不是无限重试的提示。
  验证：[`hub/test/twrite_pipeline_test.gleam`](../../hub/test/twrite_pipeline_test.gleam) `execute_when_goal_send_fails_settles_dispatch_reservation_test`、`execute_when_goal_action_limit_is_full_marks_compensation_without_second_send_test`。
- 未注册动词在预算预扣前拒绝，不消耗 Goal 动作额度；没有 Goal 关联的独立 ctl 写入也不扣某个 Goal 的 `max-actions`。不要虚构“每次猜路径都会扣预算”的账目。
  验证：[`hub/test/twrite_pipeline_test.gleam`](../../hub/test/twrite_pipeline_test.gleam) `execute_when_goal_verb_is_unregistered_preserves_action_budget_test`；[`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_05_unlisted_control_write_rejects_without_journal_or_budget_entries`。
- 推荐模式始终是“先列举、读定义、核对卡片，再写一次并保存 taskId”。它减少无效请求和错误参数，但不改变上述记账边界。

## Deploy 操作 checklist

1. `walk /svc`，选择一个实际返回的节点。
2. `walk /svc/<node>/ctl`，选择一个实际返回且在随包卡片中有定义的动词。
3. `read` 该 ctl，并用 `stat` 核对条目；按卡片参数摘要构造 JSON `body`。
4. 带 Tasks capability 调用一次 `write`，保存返回的 `taskId`。
5. 反复 `tasks/get`，直到 `completed`、`failed` 或需要人工处理的 `input_required`；只有 `completed` 可作为该独立 deploy 动作成功的证据。
6. 若操作入口是 `/goal/new`，则把回执仅视为 Goal 受理，继续读取 Goal 的实时任务状态，不把独立动作的完成语义套用到整个 Goal。

验证：结构化 deploy 流程由 [`e2e/exit_criterion_4_test.py`](../../e2e/exit_criterion_4_test.py) `test_mcp_deploy_when_polled_reaches_success_without_stale_status` 逐步执行；Goal 受理边界由 [`e2e/mcp_bridge_test.py`](../../e2e/mcp_bridge_test.py) `test_03_goal_write_returns_durable_goal_handle` 验证。
