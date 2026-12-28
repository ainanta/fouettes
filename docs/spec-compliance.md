# M0 规格符合性核对表

版本：`v0.1.0-m0`。核对范围为 `docs/fouettes-spec.md` §0–§9 及已接受 ADR。判定规则：实现位置必须存在，证据列必须给出可当场重跑的测试文件或命令；仅有声明而没有验证证据即为阻塞项。

本轮审计修复了 Goal 审计投影字段缺失、在线节点事实未接入、快照随机源未注入、数据库路径可重合、OOM 与清理失败优先级不清，以及快照引用和恢复角色覆盖缺口。最终结论：**无阻塞项**。

本文的 privileged `just e2e` 均指在固定 helper 与 cgroup 委托就绪后执行：`FOUETTES_E2E_HARNESS_SANDBOX_READY=1 FOUETTES_E2E_REQUIRE_SANDBOX=1 FOUETTES_SANDBOX_E2E_READY=1 just e2e`。普通用户下产生环境 skip 的运行不属于通过证据。

## §0 定位

| 宣称 | 实现位置 | 验证证据（测试文件 / 命令） |
| --- | --- | --- |
| 资源经 9P 动词命名空间访问，强制逻辑位于服务端 | `hub/src/ninep/`、`hub/src/authz/`、`hub/src/verb/pipeline.gleam` | `hub/test/ninep_authz_test.gleam`、`hub/test/twrite_pipeline_test.gleam`；`cd hub && gleam test` |
| 查询、执行、探活、补偿和人员查询形成异步闭环 | `hub/src/goal/orchestration.gleam`、`cli/src/goal_show.rs` | `e2e/exit_criterion_1_test.py`、`e2e/exit_criterion_2_test.py`；`just e2e` |
| 执行面可审计、可补偿；不承诺推理过程按比特复现 | `hub/src/store/audit.gleam`、`docs/audit-boundary.md` | `hub/test/audit_v1_test.gleam`；`cd hub && gleam test` |

## §1 技术栈与模块划分

| 宣称 | 实现位置 | 验证证据（测试文件 / 命令） |
| --- | --- | --- |
| Hub 使用 Gleam/BEAM，Agent/CLI 使用 Rust，Executor 层可多语言 | `hub/`、`agent/`、`cli/`、`executors/gleam-ref/`、`sdks/python-executor/` | `just ci` |
| 只有 intent、Executor stdio 帧、9P 三条协议边界 | `proto/src/lib.rs`、`proto/intent.cddl`、`proto/executor-protocol.md` | `proto/tests/uplink.rs`、`proto/tests/executor_frames.rs`；`cargo test --workspace` |
| Agent 是节点唯一部署组件，热加载限制在 Gleam Executor 内 | `scripts/install-agent.sh`、`executors/gleam-ref/src/hot_reload.gleam` | `executors/gleam-ref/test/hot_reload_test.gleam`；`cd executors/gleam-ref && gleam test` |

## §2 协议族

| 宣称 | 实现位置 | 验证证据（测试文件 / 命令） |
| --- | --- | --- |
| 9P2000.L 仅实现所需 op，未支持 op 失败关闭 | `ninep` Hex 包（`ninep/wire`、`ninep/connection`）、`hub/src/ninep/handler.gleam` | `hub/test/ninep_wire_test.gleam`、`hub/test/ninep_connection_test.gleam`；`cd hub && gleam test` |
| 合成 mode 与服务端鉴权双层生效，越权写审计且隐藏路径存在性 | `hub/src/authz/mode.gleam`、`hub/src/authz/view.gleam` | `hub/test/authz_view_test.gleam`、`hub/test/ninep_authz_test.gleam`；`cd hub && gleam test` |
| 挂载禁用内核缓存，兼容性代价进入运维文档 | `docs/ops.md`、`docs/adr/0006-e2e-harness.md` | `rg -n -e 'cache=none' -e '缓存' docs/ops.md` |
| Twrite 是单个完整消息，body 上限 64 KiB | `hub/src/verb/pipeline.gleam`、`hub/src/ninep/handler.gleam` | `hub/test/twrite_pipeline_test.gleam`；`cd hub && gleam test` |
| 9P/Intent 强制 TLS 1.3 和双向证书校验，无跳过开关 | `hub/src/security/tls.gleam`、`pki/src/lib.rs`、`agent/fouettes-agent/src/uplink.rs` | `hub/test/mtls_test.gleam`、`pki/src/lib.rs`；`cd hub && gleam test && cargo test -p fouettes-pki` |
| M0 只签发运维/开发类别，吊销列表启动加载 | `pki/src/main.rs`、`pki/src/lib.rs`、`hub/src/security/certificate_ffi.erl` | `pki/src/lib.rs`、`e2e/exit_criterion_3_test.py`；`cargo test -p fouettes-pki && just e2e` |
| Intent 与 9P 分监听，节点配置、租约、退避和路径默认值集中管理 | `fouettes-config/src/lib.rs`、`hub/src/intent_transport/` | `fouettes-config/src/lib.rs`；`cargo test -p fouettes-config` |
| Agent journal 独立、WAL/FULL，数据路径只能来自本地映射 | `agent/fouettes-agent/src/journal.rs`、`agent/fouettes-agent/src/snapshot.rs` | `journal_when_opened_uses_wal_and_stores_received_intent_bytes`、`agent_config_when_journal_shares_hub_database_rejects`；`cargo test -p fouettes-agent && cargo test -p fouettes-config agent_config_when_journal_shares_hub_database_rejects` |
| Intent 使用大端长度帧、封闭确定性 CBOR 和 1 MiB 上限 | `proto/src/uplink.rs`、`proto/src/intent.rs` | `proto/tests/uplink.rs`、`proto/tests/intent_vectors.rs`；`cargo test -p fouettes-proto` |
| ACK、终态、准入拒收和 Executor 事件语义封闭且可持久重报 | `proto/src/uplink.rs`、`hub/src/store/response.gleam` | `hub/test/uncertain_response_test.gleam`、`hub/test/intent_projection_test.gleam`；`cd hub && gleam test` |
| 节点身份由证书和 DER 指纹绑定，租约过期单调 fencing | `hub/src/store/node_identity.gleam` | `hub/test/node_identity_test.gleam`；`cd hub && gleam test` |
| 数据 result 可携带规范 snapshot_id，旧 result 保持兼容 | `proto/src/intent.rs`、`hub/src/store/response.gleam` | `proto/tests/intent_vectors.rs`、`hub/test/uncertain_response_test.gleam`；`cargo test -p fouettes-proto && cd hub && gleam test` |
| Executor 五类消息、串行调用、健康检查、TERM/KILL 和重启预算 | `proto/src/executor/`、`agent/fouettes-agent/src/supervisor.rs` | `proto/tests/executor_vectors.rs`、`agent/fouettes-agent/src/supervisor.rs`；`cargo test --workspace` |
| 数据写证明、同事务归因和证明不符确定失败 | `proto/src/executor/message.rs`、`agent/fouettes-agent/src/reconciliation.rs` | `attributed_result_when_adapter_proof_is_missing_or_concurrent_write_occurs_fails_closed`；`cargo test -p fouettes-agent` |

## §3 Hub 设计

| 宣称 | 实现位置 | 验证证据（测试文件 / 命令） |
| --- | --- | --- |
| 命名空间是骨架、节点租约和注册表实时投影，无树缓存 | `hub/src/namespace/projection.gleam` | `hub/test/namespace_projection_test.gleam`；`cd hub && gleam test` |
| last-accepted / last-rejection 是连接本地安全回执 | `hub/src/ninep/handler.gleam`、`hub/src/goal/rejection.gleam` | `hub/test/last_accepted_test.gleam`、`e2e/exit_criterion_7_test.py`；`cd hub && gleam test && just e2e` |
| 独立 Intent status/events 由权威表实时重建，事件前缀稳定 | `hub/src/store/intent_projection.gleam` | `hub/test/intent_projection_test.gleam`；`cd hub && gleam test` |
| canonical path、FNV-1a QID、持久版本和稳定 readdir | `proto/src/qid.rs`、`hub/src/qid.gleam`、`hub/src/store/qid_versions.gleam` | `proto/tests/qid_vectors.rs`、`hub/test/qid_test.gleam`、`hub/test/qid_versions_test.gleam`；`cargo test -p fouettes-proto && cd hub && gleam test` |
| 注册表 inverse NOT NULL，数据动词必须有快照钩子 | `hub/priv/migrations/`、`hub/src/store/registry.gleam` | `hub/test/registry_test.gleam`；`cd hub && gleam test` |
| policy_default 只接受 abort/rollback，内置名称不可注册 | `hub/src/store/registry.gleam`、`scripts/check-builtins.sh` | `hub/test/registry_test.gleam`；`cd hub && gleam test && scripts/check-builtins.sh` |
| Twrite 顺序为鉴权、schema、前置条件、锁与 journal、编码、发送 | `hub/src/verb/pipeline.gleam` | `hub/test/twrite_pipeline_test.gleam`；`cd hub && gleam test` |
| request_schema 是封闭可递归校验子集，未知结构和额外字段拒绝 | `hub/src/verb/schema.gleam` | `hub/test/verb_schema_test.gleam`；`cd hub && gleam test` |
| 前置条件使用白名单求值，服务与在线节点来自实时投影，不虚构服务状态 | `hub/src/verb/precondition.gleam`、`hub/src/verb/pipeline.gleam` | `hub/test/verb_precondition_test.gleam`、`default_conditions_when_lease_projection_has_nodes_exposes_online_facts_test`；`cd hub && gleam test` |
| before-image、Intent 和 QID 版本在同一事务提交，发送失败可审计且不重复预扣 | `hub/src/store/journal.gleam`、`hub/src/verb/pipeline.gleam` | `execute_when_send_fails_returns_error_after_durable_journal_test`、`execute_when_goal_send_fails_settles_dispatch_reservation_test`；`cd hub && gleam test` |
| Hub SQLite 保存 registry、journal/audit、Goal 和租约，终态不可改写 | `hub/src/store/`、`hub/priv/migrations/` | `hub/test/store_test.gleam`、`hub/test/uncertain_response_test.gleam`；`cd hub && gleam test` |
| 原始 result 字节保存，终态重报幂等，冲突终态拒绝 | `hub/src/store/response.gleam` | `result_response_when_replayed_preserves_original_bytes_test`；`cd hub && gleam test` |

## §4 Goal 与 Planner

| 宣称 | 实现位置 | 验证证据（测试文件 / 命令） |
| --- | --- | --- |
| /goal/new 提交时校验服务、selector 和动词，目标锁冲突拒绝 | `hub/src/goal/submission.gleam`、`hub/src/store/target_lock.gleam` | `hub/test/goal_submission_test.gleam`、`hub/test/target_lock_test.gleam`；`cd hub && gleam test` |
| Manifest v2 单一 schema，M0 静态拒绝 canary、queue、百分比 abort | `hub/src/manifest/`、`hub/src/goal/m0_rejection.gleam` | `hub/test/manifest_parser_test.gleam`、`e2e/exit_criterion_7_test.py`；`cd hub && gleam test && just e2e` |
| 服务端 playbook 固化计划，客户端不能下发或修改动作 | `hub/src/goal/playbook.gleam`、`hub/src/store/plan.gleam` | `hub/test/planner_test.gleam`、`hub/test/goal_orchestration_test.gleam`；`cd hub && gleam test` |
| 动作串行派发，全部成功后才进入探活 | `hub/src/goal/orchestration.gleam` | `accepted_goal_when_advanced_dispatches_durable_plan_in_order_test`；`cd hub && gleam test` |
| probe 观察窗、至少一次成功、固定周期与串行 criterion | `hub/src/goal/probe.gleam`、`hub/src/goal/orchestration.gleam` | `probes_when_stable_for_full_window_complete_success_and_consume_budget_test`、`delayed_scheduler_when_window_has_no_success_dispatches_probe_before_success_test`；`cd hub && gleam test` |
| probe 失败按服务作者策略收窄，逆序补偿且不确定态优先停止 | `hub/src/goal/compensation.gleam`、`hub/src/goal/orchestration.gleam` | `probe_failure_when_two_actions_succeeded_compensates_in_exact_reverse_order_test`、`uncertain_during_compensation_stops_all_remaining_automatic_work_test`；`cd hub && gleam test` |
| 数据恢复只经两个内置快照能力，引用缺失、错配和非数据携带均拒绝 | `hub/src/goal/compensation.gleam`、`hub/src/store/response.gleam` | `hub/test/compensation_test.gleam`、`hub/test/uncertain_response_test.gleam`；`cd hub && gleam test` |
| 补偿、批准和最终 Goal 状态原子持久化，锁在最终完结释放 | `hub/src/goal/approval.gleam`、`hub/src/store/approval.gleam` | `hub/test/approval_gate_test.gleam`、`hub/test/goal_orchestration_test.gleam`；`cd hub && gleam test` |
| action/probe 与 compensation 独立预扣、结算和干预，失败不退步 | `hub/src/goal/budget.gleam`、`hub/src/store/budget.gleam` | `hub/test/goal_budget_test.gleam`；`cd hub && gleam test` |
| 五项预算均触发统一干预，迟到响应不重启 Goal | `hub/src/goal/engine.gleam` | `hub/test/goal_budget_test.gleam`、`e2e/exit_criterion_5_test.py`；`cd hub && gleam test && just e2e` |
| action、probe、compensation 的崩溃重发复用原 Intent，不重复预扣 | `hub/src/goal/orchestration.gleam` | `pending_action_when_advance_recovers_replays_original_intent_once_test` 等三项；`cd hub && gleam test` |
| spec 不可变，status/events/result/audit-trail 是权威数据投影 | `hub/src/store/goal.gleam`、`hub/src/namespace/projection.gleam` | `hub/test/goal_namespace_test.gleam`、`hub/test/goal_events_ninep_test.gleam`；`cd hub && gleam test` |
| 目标锁按服务+节点粒度，启动对账残留和缺失锁 | `hub/src/store/target_lock.gleam` | `hub/test/target_lock_test.gleam`；`cd hub && gleam test` |
| 完结满 7 天转冷，审计保留，goal show 只读渲染完整链 | `hub/src/store/goal.gleam`、`cli/src/goal_show.rs` | `cli/tests/goal_show_command.rs`、`e2e/exit_criterion_2_test.py`；`cargo test -p fouettes --test goal_show_command && just e2e` |
| Rwrite 仅表示受理，不在 9P 内等待 Agent 结果 | `hub/src/verb/pipeline.gleam`、`mcp-bridge/src/task.rs` | `hub/test/twrite_pipeline_test.gleam`、`e2e/exit_criterion_4_test.py`；`cd hub && gleam test && just e2e` |
| 离线队列和 TTL 不在 M0，queue 提交明确拒绝 | `hub/src/goal/m0_rejection.gleam`、`docs/m1-readiness.md` | `python3 scripts/check-m1-readiness.py && just e2e` |

## §5 Agent 设计

| 宣称 | 实现位置 | 验证证据（测试文件 / 命令） |
| --- | --- | --- |
| journal 顺序 received → before-image → executed → result，失败例外封闭 | `agent/fouettes-agent-core/src/journal.rs`、`agent/fouettes-agent/src/journal.rs` | `journal_when_transition_skips_or_moves_backward_rejects_update` 等；`cargo test -p fouettes-agent` |
| received 提交后才 ACK，执行前提交 executed，快照失败不调用 Executor | `agent/fouettes-agent/src/state_machine.rs`、`snapshot.rs` | `receive_when_received_commit_fails_returns_no_ack`、`snapshot_when_source_cannot_checkpoint_blocks_execution_and_replays_failure`；`cargo test -p fouettes-agent` |
| 崩溃恢复区分幂等、非幂等和数据不确定态，缓存终态只重报 | `agent/fouettes-agent/src/state_machine.rs`、`reconciliation.rs` | `e2e/exit_criterion_6_test.py`、`recover_when_non_idempotent_executed_was_interrupted_persists_uncertain`；`cargo test -p fouettes-agent && just e2e` |
| 相同幂等键语义去重，冲突工作拒绝，不额外执行 | `agent/fouettes-agent/src/state_machine.rs`、`journal.rs` | `receive_when_duplicate_key_has_different_intent_rejects_conflict` 等；`cargo test -p fouettes-agent` |
| 执行失败使用稳定 error.code，不作为成功或 uncertain | `agent/fouettes-agent/src/state_machine.rs`、`hub/src/store/response.gleam` | `advance_when_executor_fails_persists_and_replays_cached_failure`、`failure_response_when_replayed_preserves_terminal_without_uncertainty_test`；`cargo test --workspace && cd hub && gleam test` |
| fencing token 严格单调，epoch 与 received 同事务，校准不退步 | `agent/fouettes-agent/src/journal.rs`、`state_machine.rs` | `fencing_when_received_insert_fails_rolls_back_epoch_in_the_same_transaction` 等；`cargo test -p fouettes-agent` |
| 断链只完成已收工作，不接收新工作或自主重试 | `agent/fouettes-agent-core/src/partition.rs`、`agent/fouettes-agent/src/state_machine.rs` | `drain_when_connection_is_lost_rejects_new_work_and_finishes_received_work`；`cargo test -p fouettes-agent` |
| 五个内置回滚名称封闭、幂等且不可被 Executor 占用 | `agent/fouettes-agent/src/builtins/`、`scripts/check-builtins.sh` | `builtins_when_table_is_read_contains_exactly_five_idempotent_names`；`cargo test -p fouettes-agent && scripts/check-builtins.sh` |
| 服务控制使用固定无 shell helper，文件恢复原子替换并保留属主权限 | `agent/fouettes-agent/src/builtins/` | `agent/fouettes-agent/src/builtins/tests.rs`；`cargo test -p fouettes-agent` |
| 快照恢复快照描述符持续持有，停服后不按路径重开 | `agent/fouettes-agent/src/builtins/snapshot_replace.rs` | `snapshot_replace_when_retention_deletes_open_snapshot_during_stop_restores_and_restarts`；`cargo test -p fouettes-agent` |
| 普通 Agent 非 root，Executor 独立身份、cgroup、只读挂载和整体清理 | `agent/fouettes-agent/src/sandbox.rs`、`scripts/install-agent.sh` | `agent/fouettes-agent/tests/sandbox.rs`；`just test-sandbox` |
| OOM、清理失败和重启预算均形成确定失败，OOM 事件仍上报 | `agent/fouettes-agent/src/supervisor.rs` | `supervisor_when_oom_and_cleanup_fail_preserves_cleanup_failure_and_reports_oom`、`supervisor_when_sandboxed_executor_ooms_returns_failure_and_reports_event`；`cargo test -p fouettes-agent && just test-sandbox` |
| seccomp/Landlock 只有显式未实现脚手架，生产仍使用 M0 沙箱 | `agent/fouettes-agent/src/sandbox.rs`、`docs/m1-readiness.md` | `hardening_sandboxes_when_called_return_unimplemented_without_preparing_io`；`cargo test -p fouettes-agent` |

## §6 SQLite 快照与人工闸门

| 宣称 | 实现位置 | 验证证据（测试文件 / 命令） |
| --- | --- | --- |
| 快照前完整 TRUNCATE checkpoint，VACUUM INTO 原子发布规范 ULID 文件 | `agent/fouettes-agent/src/snapshot.rs` | `snapshot_when_data_intent_succeeds_preserves_tables_baseline_and_permissions`；`cargo test -p fouettes-agent` |
| 快照 ID 使用注入时钟与随机源，权限和目录边界固定 | `agent/fouettes-agent/src/snapshot.rs` | 同上测试断言固定时钟/熵生成值及 `0700/0600`；`cargo test -p fouettes-agent` |
| 低磁盘水位和探测失败在 checkpoint 与执行前硬拒绝 | `agent/fouettes-agent/src/snapshot.rs`、`fouettes-config/src/lib.rs` | `snapshot_when_space_is_below_watermark_blocks_intent_before_checkpoint_and_execution`、`snapshot_when_space_probe_fails_does_not_checkpoint_source`；`cargo test -p fouettes-agent` |
| 数据 before-image 与写后状态进入有序对账事件 | `agent/fouettes-agent/src/journal.rs`、`reconciliation.rs` | `reconciliation_chain_when_data_results_succeed_preserves_durable_write_order`；`cargo test -p fouettes-agent` |
| adapter 证明、同事务 Intent 标记、data_version 和写后实测全部校验 | `agent/fouettes-agent/src/reconciliation.rs`、`executors/gleam-ref/src/sample_verbs.gleam` | `attributed_result_when_post_write_measurement_fails_is_not_cached_as_success` 等；`cargo test -p fouettes-agent` |
| 回滚前对账，源状态变化或并发写要求重新批准 | `agent/fouettes-agent-core/src/reconciliation.rs`、`agent/fouettes-agent/src/builtins/` | `rollback_when_write_races_reconciliation_requires_fresh_approval`；`cargo test -p fouettes-agent` |
| 基础版只比较 size/WAL，hash 对账保留 M1 | `agent/fouettes-agent-core/src/reconciliation.rs`、`docs/m1-readiness.md` | `cargo test -p fouettes-agent-core --all-features` |
| 默认人工闸门、expected_intent_id、防 sibling 和单并行 continuation | `hub/src/goal/approval.gleam`、`mcp-bridge/src/server.rs` | `hub/test/approval_gate_test.gleam`、`mcp-bridge/src/server.rs`；`cargo test --workspace && cd hub && gleam test` |
| 批准后重新对账并异步 continuation，原失败 Intent 不重放 | `hub/src/store/approval.gleam`、`agent/fouettes-agent/src/builtins/` | `e2e/exit_criterion_1_test.py`、`e2e/exit_criterion_4_test.py`；`just e2e` |
| 审批超时进入 failed-unresolved，永不自动覆盖人工数据 | `hub/src/goal/approval.gleam` | `test_data_rollback_when_approval_times_out_never_overwrites_human_write`；`just e2e` |
| retention 同时应用最新 3 份、7 天 TTL 和活动引用豁免 | `agent/fouettes-agent-core/src/retention.rs`、`agent/fouettes-agent/src/retention.rs` | `retention_when_limits_both_apply_reports_combined_cause` 等；`cargo test -p fouettes-agent` |
| 清扫器 no-follow 枚举与 unlinkat，证据失败整轮不删除 | `agent/fouettes-agent/src/retention.rs` | `retention_when_intermediate_directory_is_replaced_never_deletes_through_new_link`；`cargo test -p fouettes-agent` |

## §7 外部操作接入

| 宣称 | 实现位置 | 验证证据（测试文件 / 命令） |
| --- | --- | --- |
| MCP 无 initialize/Session-Id，stdio 换行 JSON-RPC，仅四个工具 | `mcp-bridge/src/server.rs`、`mcp-bridge/src/main.rs` | `mcp-bridge/src/server.rs`、`e2e/mcp_bridge_test.py`；`cargo test -p fouettes-mcp-bridge && python3 e2e/mcp_bridge_test.py` |
| write 与 Tasks 句柄关联同一顺序 9P 连接，未声明能力时无副作用拒绝 | `mcp-bridge/src/server.rs`、`cli/src/remote.rs` | `write_when_tasks_capability_is_missing_rejects_before_connecting`、`e2e/exit_criterion_4_test.py`；`cargo test -p fouettes-mcp-bridge && just e2e` |
| Goal/Intent 生命周期映射 completed/failed/working/input_required | `mcp-bridge/src/task.rs` | `mcp-bridge/src/task.rs`、`e2e/exit_criterion_4_test.py`；`cargo test -p fouettes-mcp-bridge && just e2e` |
| MRTR 仅经 expected_intent_id 批准，decline/cancel 不改变 Hub 状态 | `mcp-bridge/src/server.rs`、`hub/src/goal/approval.gleam` | `test_mrtr_when_data_rollback_needs_approval_accepts_and_completes`；`just e2e` |
| status 不缓存，只有 verb 目录清单有非零 TTL 提示 | `mcp-bridge/src/server.rs`、`cli/src/prompt.rs` | `mcp-bridge/src/server.rs`、`e2e/exit_criterion_4_test.py`；`cargo test -p fouettes-mcp-bridge && just e2e` |
| 注册表同时投影命名空间和提示词卡片，CI 逐字节比对 | `cli/src/prompt.rs`、`scripts/check-prompt-cards.sh` | `cli/tests/prompt_command.rs`；`scripts/check-prompt-cards.sh` |
| skill 不复制注册表，发布包含即时卡片且确定性可重建 | `skills/fouettes-ops/`、`scripts/package-skill-context.sh` | `scripts/check-skill-context.sh`、`e2e/exit_criterion_4_test.py`；`scripts/check-skill-context.sh && just e2e` |
| JSON 任意层级拒绝重复键，schema 定型后直接进入确定性 CBOR | `hub/src/bridge/`、`mcp-bridge/src/json.rs` | `hub/test/bridge_test.gleam`、`mcp-bridge/src/json.rs`；`cargo test --workspace && cd hub && gleam test` |
| 整数不经 f64，非有限浮点、越界和附加字段拒绝 | `hub/src/bridge/json.gleam`、`hub/src/bridge/schema.gleam` | `hub/test/bridge_test.gleam`、`hub/test/verb_schema_test.gleam`；`cd hub && gleam test` |
| 审计 args/result hash 是原始确定性 CBOR 的 SHA-256 | `hub/src/store/audit.gleam`、`cli/src/goal_show.rs` | `hub/test/audit_v1_test.gleam`、`e2e/exit_criterion_2_test.py`；`cd hub && gleam test && just e2e` |
| CBOR/intent/Executor 帧共享向量在 Rust、Gleam 和 Python 间一致 | `proto/test-vectors/`、`sdks/python-executor/tests/` | `cargo test -p fouettes-proto && cd hub && gleam test && cd ../executors/gleam-ref && gleam test && cd ../../sdks/python-executor && PYTHONPATH=src python3 -m unittest discover -s tests` |
| 预算五件套在运行时强制执行，不由外部工具自行解释 | `hub/src/goal/budget.gleam`、`hub/src/goal/engine.gleam` | `e2e/exit_criterion_5_test.py`；`just e2e` |

## §8 安全与审计

| 宣称 | 实现位置 | 验证证据（测试文件 / 命令） |
| --- | --- | --- |
| 密钥类别与节点 class 二次约束，不提供任意 shell 权限 | `pki/src/lib.rs`、`hub/src/authz/`、`scripts/fouettes-agent.sudoers` | `e2e/exit_criterion_3_test.py`、`scripts/check-key-material.sh`；`just e2e && scripts/check-key-material.sh` |
| 动词注册 Ed25519 签名覆盖完整封闭载荷，reviewer 证书路径和吊销有效 | `hub/src/security/reviewer.gleam`、`hub/src/store/registry.gleam` | `hub/test/registry_test.gleam`、`hub/test/reviewer_test_ffi.erl`；`cd hub && gleam test` |
| 审计只追加，path 与完整 QID、verb、CBOR 哈希和严重级别可查 | `hub/src/store/audit.gleam`、`cli/src/goal_show.rs` | `hub/test/audit_v1_test.gleam`、`cli/tests/goal_show_command.rs`；`cd hub && gleam test && cargo test -p fouettes --test goal_show_command` |
| uncertain 与 emergency 审计同事务，重复终态不重复追加 | `hub/src/store/response.gleam` | `uncertain_response_when_recorded_projects_status_and_stops_automation_test`、`uncertain_response_when_audit_fails_rolls_back_terminal_row_test`；`cd hub && gleam test` |
| prev_hash 保留 NULL，外部锚定插件无 Store 写句柄且默认 null | `hub/src/store/anchor.gleam`、`docs/audit-boundary.md` | `hub/test/audit_v1_test.gleam`；`cd hub && gleam test` |
| 执行面 replay 边界明确，不扩大为推理过程复现承诺 | `docs/audit-boundary.md` | `rg -n -e '执行面' -e '不得宣称' docs/audit-boundary.md` |
| 机密材料不进入源码、普通夹具、日志或错误消息 | `pki/testdata/` 唯一测试私钥边界、`scripts/check-key-material.sh` | `scripts/check-key-material.sh`；`just ci` |

## §9 M0 范围与出口标准

| 宣称 | 实现位置 | 验证证据（测试文件 / 命令） |
| --- | --- | --- |
| 单 Hub+Agent、SQLite 数据服务、Manifest v2、审计、双密钥、MCP、卡片、skill 和 retention 均在范围内 | 本表 §2–§8 对应模块 | `just ci && just test-sandbox && just e2e` |
| 出口标准 1：deploy/heal、探活、自动补偿和数据人工闸门 | `e2e/exit_criterion_1_test.py` | `just e2e`；最近通过 `2026-12-27T14:53:21Z` |
| 出口标准 2：goal show 渲染完整决策与执行链，含冷 Goal | `e2e/exit_criterion_2_test.py` | `just e2e`；最近通过 `2026-12-27T14:53:21Z` |
| 出口标准 3：双密钥视图隔离和 audit v1 | `e2e/exit_criterion_3_test.py` | `just e2e`；最近通过 `2026-12-27T14:53:21Z` |
| 出口标准 4：MCP、操作准则、注册表卡片和 MRTR | `e2e/exit_criterion_4_test.py` | `just e2e`；最近通过 `2026-12-27T14:53:21Z` |
| 出口标准 5：五项预算失败并补偿 | `e2e/exit_criterion_5_test.py` | `just e2e`；最近通过 `2026-12-27T14:53:21Z` |
| 出口标准 6：executed 前后崩溃恢复 | `e2e/exit_criterion_6_test.py` | `just e2e`；最近通过 `2026-12-27T14:53:21Z` |
| 出口标准 7：预留字段 Rerror 与审计 | `e2e/exit_criterion_7_test.py` | `just e2e`；最近通过 `2026-12-27T14:53:21Z` |

### 出口标准最近通过时间

| 标准 | 用例文件 | 最近通过时间（UTC） |
| --- | --- | --- |
| 1 | `e2e/exit_criterion_1_test.py` | `2026-12-27T14:53:21Z` |
| 2 | `e2e/exit_criterion_2_test.py` | `2026-12-27T14:53:21Z` |
| 3 | `e2e/exit_criterion_3_test.py` | `2026-12-27T14:53:21Z` |
| 4 | `e2e/exit_criterion_4_test.py` | `2026-12-27T14:53:21Z` |
| 5 | `e2e/exit_criterion_5_test.py` | `2026-12-27T14:53:21Z` |
| 6 | `e2e/exit_criterion_6_test.py` | `2026-12-27T14:53:21Z` |
| 7 | `e2e/exit_criterion_7_test.py` | `2026-12-27T14:53:21Z` |

### 明确不进 M0 的复核

| 能力 | M0 代码边界 | 验证证据 |
| --- | --- | --- |
| 多节点 saga / canary | 仅有 Intent saga 载荷和空 `saga_states` 表；canary 静态拒绝 | `hub/src/goal/m0_rejection.gleam`、`docs/m1-readiness.md`；`python3 scripts/check-m1-readiness.py` |
| MQTT / 离线投递队列 | 无 MQTT 依赖、生产者或消费者；queue 静态拒绝 | `! rg -n -i 'mqtt' agent hub proto cli mcp-bridge`；`e2e/exit_criterion_7_test.py` |
| 紧急密钥发放 | 仅保留批准视图和审计类别，CA 签发拒绝该类别 | `pki/src/lib.rs`；`cargo test -p fouettes-pki` |
| Windows 节点 | 仅保留 Windows CLI 交叉构建入口，无节点执行面 | `justfile`、`docs/ops.md`；`rg -n 'build-cli-windows' justfile` |
| xxhash64 对账 | feature 只保留脚手架，任何调用返回未实现，生产固定 Size/WAL | `cargo test -p fouettes-agent-core --all-features` |
| seccomp / Landlock | 调用即返回未实现，不改变 M0 强制沙箱 | `cargo test -p fouettes-agent hardening_sandboxes_when_called_return_unimplemented_without_preparing_io` |
| 安全攻击语料回归集 | 不在 M0，后续渗透测试前补充 | `docs/fouettes-spec.md` §9；本发布不宣称具备该能力 |

### 最终回归记录

| 检查 | 结果 | 完成时间（UTC） |
| --- | --- | --- |
| `just ci` | 通过 | 2026-12-27T14:33:08Z |
| `just test-sandbox` | 通过，真实特权用例无 ignore | 2026-12-27T13:47:15Z |
| 第 1 次 privileged `just e2e` | 通过，无 flake、无必需用例 skip | 2026-12-27T14:39:07Z |
| 第 2 次 privileged `just e2e` | 通过，无 flake、无必需用例 skip | 2026-12-27T14:46:21Z |
| 第 3 次 privileged `just e2e` | 通过，无 flake、无必需用例 skip | `2026-12-27T14:53:21Z` |
| `cargo test -p fouettes-agent-core --all-features` | 30 项通过，M1 开关不改变 M0 行为 | 2026-12-27T11:25:33Z |
| CBOR / Intent / Executor 跨语言向量 | 定向共享向量测试及最终 `just ci` 全部通过 | 2026-12-27T13:56:18Z |
