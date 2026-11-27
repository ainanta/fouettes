//! Default-deny allowlist for fields sent across protocol boundaries.
//! 跨协议边界下发字段的默认拒绝白名单。

/// Summary: QID fields visible in namespace responses and serialized audit data.
/// 命名空间响应与序列化审计数据中可见的 QID 字段。
pub const QID_VISIBLE_FIELDS: [&str; 3] = ["path", "type", "version"];

/// Summary: Intent fields visible on the hub-to-agent protocol boundary.
/// hub→agent 协议边界可见的 Intent 字段。
pub const INTENT_VISIBLE_FIELDS: [&str; 11] = [
    "intent_id",
    "goal_id",
    "fencing_token",
    "idempotency_key",
    "idempotent",
    "touches_data",
    "verb",
    "target",
    "args",
    "deadline",
    "saga",
];

/// Summary: nested saga fields visible inside an Intent.
/// Intent 内可见的嵌套 saga 字段。
pub const SAGA_VISIBLE_FIELDS: [&str; 2] = ["step", "compensation"];

/// Summary: union of fields visible in ACK, result, failure, uncertain, and rejected responses.
/// ACK、result、failure、uncertain 与 rejected 响应中可见字段的并集。
pub const INTENT_RESPONSE_VISIBLE_FIELDS: [&str; 6] = [
    "intent_id",
    "status",
    "result",
    "snapshot_id",
    "reason",
    "error",
];

/// Summary: union of fields visible in agent lease, response, and executor-event envelopes.
/// Agent 租约、响应与 executor 事件 envelope 中可见字段的并集。
pub const AGENT_UPLINK_VISIBLE_FIELDS: [&str; 6] =
    ["type", "ttl_ms", "response", "executor", "event", "reason"];

/// Summary: union of fields visible in hub lease and Intent envelopes.
/// Hub 租约与 Intent envelope 中可见字段的并集。
pub const HUB_DOWNLINK_VISIBLE_FIELDS: [&str; 4] =
    ["type", "fencing_token", "expires_at", "intent"];

/// Summary: executor registration fields visible on the child-to-agent boundary.
/// 子进程到 agent 边界可见的 executor 注册字段。
pub const EXECUTOR_REGISTER_VISIBLE_FIELDS: [&str; 5] = [
    "protocol_version",
    "type",
    "executor",
    "executor_version",
    "verbs",
];

/// Summary: invocation fields visible on the agent-to-executor boundary.
/// agent 到 executor 边界可见的调用字段。
pub const EXECUTOR_INVOKE_VISIBLE_FIELDS: [&str; 7] = [
    "protocol_version",
    "type",
    "intent_id",
    "verb",
    "target",
    "args",
    "deadline",
];

/// Summary: progress fields visible on the child-to-agent boundary.
/// 子进程到 agent 边界可见的进度字段。
pub const EXECUTOR_PROGRESS_VISIBLE_FIELDS: [&str; 5] = [
    "protocol_version",
    "type",
    "intent_id",
    "percent",
    "message",
];

/// Summary: union of success and failure fields visible in executor results.
/// executor 结果中成功与失败可见字段的并集。
pub const EXECUTOR_RESULT_VISIBLE_FIELDS: [&str; 7] = [
    "protocol_version",
    "type",
    "intent_id",
    "status",
    "output",
    "error",
    "data_write_proof",
];

/// Summary: non-secret SQLite transaction evidence fields visible in successful data results.
/// 成功数据结果中可见的非机密 SQLite 事务证据字段。
pub const EXECUTOR_DATA_WRITE_PROOF_VISIBLE_FIELDS: [&str; 6] = [
    "before_size",
    "before_wal_frames",
    "before_data_version",
    "after_size",
    "after_wal_frames",
    "after_data_version",
];

/// Summary: structured error fields visible inside a failed executor result.
/// 失败 executor 结果内可见的结构化错误字段。
pub const EXECUTOR_ERROR_VISIBLE_FIELDS: [&str; 2] = ["code", "message"];

/// Summary: structured failure fields visible inside an Intent failure response.
/// Intent 失败响应内可见的结构化错误字段。
pub const EXECUTION_ERROR_VISIBLE_FIELDS: [&str; 2] = ["code", "message"];

/// Summary: health report fields visible on the child-to-agent boundary.
/// 子进程到 agent 边界可见的健康报告字段。
pub const EXECUTOR_HEALTH_VISIBLE_FIELDS: [&str; 4] =
    ["protocol_version", "type", "status", "message"];

/// Summary: fields visible in a connection-local accepted-write receipt.
/// 连接本地写受理回执中可见的字段。
pub const WRITE_RECEIPT_VISIBLE_FIELDS: [&str; 3] = ["goal_id", "intent_id", "path"];

/// Summary: non-secret registered fields visible when reading a service control definition.
/// 读取服务控制定义时可见的非机密注册字段。
pub const CONTROL_DEFINITION_VISIBLE_FIELDS: [&str; 3] =
    ["inverse", "preconditions", "request_schema"];

/// Summary: fields visible in live Goal status, including the correlated approval Intent.
/// 实时 Goal 状态中可见的字段，包括关联的批准 Intent。
pub const GOAL_STATUS_VISIBLE_FIELDS: [&str; 7] = [
    "approval_deadline",
    "approval_intent_id",
    "awaiting_approval",
    "details",
    "failed_unresolved",
    "state",
    "uncertain",
];

/// Summary: fields visible in a live Intent status projection.
/// 实时 Intent 状态投影中可见的字段。
pub const INTENT_STATUS_VISIBLE_FIELDS: [&str; 6] = [
    "intent_id",
    "goal_id",
    "state",
    "result",
    "reason",
    "received_at",
];

/// Summary: fields visible in one Intent lifecycle event.
/// 一条 Intent 生命周期事件中可见的字段。
pub const INTENT_EVENT_VISIBLE_FIELDS: [&str; 7] = [
    "action",
    "detail",
    "intent_id",
    "goal_id",
    "occurred_at",
    "sequence",
    "status",
];

/// Summary: fields visible in MCP task creation, polling and notification payloads.
/// MCP 任务创建、轮询与通知载荷中可见的字段。
pub const MCP_TASK_VISIBLE_FIELDS: [&str; 12] = [
    "resultType",
    "taskId",
    "status",
    "statusMessage",
    "createdAt",
    "lastUpdatedAt",
    "ttlMs",
    "pollIntervalMs",
    "inputRequests",
    "result",
    "error",
    "_meta",
];

/// Summary: fields visible in the four fixed MCP tool results.
/// 四个固定 MCP 工具结果中可见的字段。
pub const MCP_TOOL_RESULT_VISIBLE_FIELDS: [&str; 10] = [
    "path",
    "entries",
    "value",
    "qid",
    "mode",
    "size",
    "content",
    "structuredContent",
    "resultType",
    "_meta",
];

/// Summary: fields visible in one MCP directory entry.
/// 一个 MCP 目录项中可见的字段。
pub const MCP_DIRECTORY_ENTRY_VISIBLE_FIELDS: [&str; 4] = ["name", "offset", "entryType", "qid"];

/// Summary: cache hints visible in MCP result metadata.
/// MCP 结果元数据中可见的缓存提示。
pub const MCP_META_VISIBLE_FIELDS: [&str; 1] = ["ttlMs"];

/// Summary: reports whether a field is visible for the named protocol object.
/// 判断指定协议对象的字段是否可见。
/// Invariants: unknown objects and fields are denied by default.
/// 未知对象与字段一律默认拒绝。
pub fn is_field_visible(object: &str, field: &str) -> bool {
    match object {
        "qid" => QID_VISIBLE_FIELDS.contains(&field),
        "intent" => INTENT_VISIBLE_FIELDS.contains(&field),
        "saga" => SAGA_VISIBLE_FIELDS.contains(&field),
        "intent_response" => INTENT_RESPONSE_VISIBLE_FIELDS.contains(&field),
        "agent_uplink" => AGENT_UPLINK_VISIBLE_FIELDS.contains(&field),
        "hub_downlink" => HUB_DOWNLINK_VISIBLE_FIELDS.contains(&field),
        "executor_register" => EXECUTOR_REGISTER_VISIBLE_FIELDS.contains(&field),
        "executor_invoke" => EXECUTOR_INVOKE_VISIBLE_FIELDS.contains(&field),
        "executor_progress" => EXECUTOR_PROGRESS_VISIBLE_FIELDS.contains(&field),
        "executor_result" => EXECUTOR_RESULT_VISIBLE_FIELDS.contains(&field),
        "executor_data_write_proof" => EXECUTOR_DATA_WRITE_PROOF_VISIBLE_FIELDS.contains(&field),
        "executor_error" => EXECUTOR_ERROR_VISIBLE_FIELDS.contains(&field),
        "execution_error" => EXECUTION_ERROR_VISIBLE_FIELDS.contains(&field),
        "executor_health" => EXECUTOR_HEALTH_VISIBLE_FIELDS.contains(&field),
        "write_receipt" => WRITE_RECEIPT_VISIBLE_FIELDS.contains(&field),
        "control_definition" => CONTROL_DEFINITION_VISIBLE_FIELDS.contains(&field),
        "goal_status" => GOAL_STATUS_VISIBLE_FIELDS.contains(&field),
        "intent_status" => INTENT_STATUS_VISIBLE_FIELDS.contains(&field),
        "intent_event" => INTENT_EVENT_VISIBLE_FIELDS.contains(&field),
        "mcp_task" => MCP_TASK_VISIBLE_FIELDS.contains(&field),
        "mcp_tool_result" => MCP_TOOL_RESULT_VISIBLE_FIELDS.contains(&field),
        "mcp_directory_entry" => MCP_DIRECTORY_ENTRY_VISIBLE_FIELDS.contains(&field),
        "mcp_meta" => MCP_META_VISIBLE_FIELDS.contains(&field),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qid_fields_are_visible_but_unknown_fields_are_denied() {
        for field in QID_VISIBLE_FIELDS {
            assert!(is_field_visible("qid", field));
        }
        assert!(!is_field_visible("qid", "internal"));
        assert!(!is_field_visible("unknown", "path"));
    }

    #[test]
    fn executor_fields_are_visible_but_unregistered_fields_are_denied() {
        for (object, fields) in [
            ("executor_register", &EXECUTOR_REGISTER_VISIBLE_FIELDS[..]),
            ("executor_invoke", &EXECUTOR_INVOKE_VISIBLE_FIELDS[..]),
            ("executor_progress", &EXECUTOR_PROGRESS_VISIBLE_FIELDS[..]),
            ("executor_result", &EXECUTOR_RESULT_VISIBLE_FIELDS[..]),
            (
                "executor_data_write_proof",
                &EXECUTOR_DATA_WRITE_PROOF_VISIBLE_FIELDS[..],
            ),
            ("executor_error", &EXECUTOR_ERROR_VISIBLE_FIELDS[..]),
            ("execution_error", &EXECUTION_ERROR_VISIBLE_FIELDS[..]),
            ("executor_health", &EXECUTOR_HEALTH_VISIBLE_FIELDS[..]),
        ] {
            for field in fields {
                assert!(is_field_visible(object, field));
            }
            assert!(!is_field_visible(object, "internal"));
        }
        assert!(!is_field_visible("executor_invoke", "executor_version"));
        assert!(!is_field_visible("executor_error", "output"));
    }

    #[test]
    fn intent_fields_are_visible_but_unregistered_fields_are_denied() {
        for (object, fields) in [
            ("intent", &INTENT_VISIBLE_FIELDS[..]),
            ("saga", &SAGA_VISIBLE_FIELDS[..]),
            ("intent_response", &INTENT_RESPONSE_VISIBLE_FIELDS[..]),
            ("agent_uplink", &AGENT_UPLINK_VISIBLE_FIELDS[..]),
            ("hub_downlink", &HUB_DOWNLINK_VISIBLE_FIELDS[..]),
        ] {
            for field in fields {
                assert!(is_field_visible(object, field));
            }
            assert!(!is_field_visible(object, "internal"));
        }
        assert!(!is_field_visible("intent", "result"));
        assert!(!is_field_visible("intent_response", "goal_id"));
    }

    #[test]
    fn bridge_fields_are_visible_but_unregistered_fields_are_denied() {
        for (object, fields) in [
            ("write_receipt", &WRITE_RECEIPT_VISIBLE_FIELDS[..]),
            ("control_definition", &CONTROL_DEFINITION_VISIBLE_FIELDS[..]),
            ("goal_status", &GOAL_STATUS_VISIBLE_FIELDS[..]),
            ("intent_status", &INTENT_STATUS_VISIBLE_FIELDS[..]),
            ("intent_event", &INTENT_EVENT_VISIBLE_FIELDS[..]),
            ("mcp_task", &MCP_TASK_VISIBLE_FIELDS[..]),
            ("mcp_tool_result", &MCP_TOOL_RESULT_VISIBLE_FIELDS[..]),
            (
                "mcp_directory_entry",
                &MCP_DIRECTORY_ENTRY_VISIBLE_FIELDS[..],
            ),
            ("mcp_meta", &MCP_META_VISIBLE_FIELDS[..]),
        ] {
            for field in fields {
                assert!(is_field_visible(object, field));
            }
            assert!(!is_field_visible(object, "session_id"));
            assert!(!is_field_visible(object, "private_key"));
        }
        assert!(!is_field_visible("mcp_meta", "status"));
    }
}
