//! Read-only Goal audit reports loaded directly from the Hub SQLite store.
//! 直接从 Hub SQLite 存储加载只读 Goal 审计报告。

use std::path::Path;
use std::time::Duration;

use fouettes_proto::{CborError, Intent, IntentError, Ulid, Value as CborValue};
use rusqlite::{Connection, OpenFlags, OptionalExtension, TransactionBehavior};
use serde::Serialize;
use serde_json::{Map as JsonMap, Number as JsonNumber, Value as JsonValue};

/// Summary: failures encountered while loading or rendering one Goal report.
/// 加载或渲染单个 Goal 报告时的失败类别。
#[derive(Debug)]
pub enum ShowError {
    /// SQLite rejected the read-only connection or query. SQLite 拒绝只读连接或查询。
    Sql(rusqlite::Error),
    /// No authoritative Goal row exists. 权威 Goal 行不存在。
    GoalNotFound(String),
    /// A stored deterministic CBOR field is invalid. 持久化的确定性 CBOR 字段非法。
    Cbor {
        /// Stable field name used in diagnostics. 诊断中使用的稳定字段名。
        field: String,
        /// Strict decoder rejection. 严格解码器的拒绝原因。
        source: CborError,
    },
    /// A stored Intent envelope is invalid. 持久化的 Intent 信封非法。
    Intent {
        /// Stable field name used in diagnostics. 诊断中使用的稳定字段名。
        field: String,
        /// Intent decoder rejection. Intent 解码器的拒绝原因。
        source: IntentError,
    },
    /// Durable values violate their persisted representation contract.
    /// 持久值违反其持久表示契约。
    InvalidData(String),
    /// JSON serialization failed. JSON 序列化失败。
    Json(serde_json::Error),
}

impl std::fmt::Display for ShowError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Sql(error) => write!(formatter, "could not read hub store: {error}"),
            Self::GoalNotFound(goal_id) => write!(formatter, "goal not found: {goal_id}"),
            Self::Cbor { field, source } => {
                write!(formatter, "invalid CBOR in {field}: {source}")
            }
            Self::Intent { field, source } => {
                write!(formatter, "invalid Intent in {field}: {source}")
            }
            Self::InvalidData(message) => write!(formatter, "invalid stored data: {message}"),
            Self::Json(error) => write!(formatter, "could not render JSON: {error}"),
        }
    }
}

impl std::error::Error for ShowError {}

impl From<rusqlite::Error> for ShowError {
    fn from(error: rusqlite::Error) -> Self {
        Self::Sql(error)
    }
}

impl From<serde_json::Error> for ShowError {
    fn from(error: serde_json::Error) -> Self {
        Self::Json(error)
    }
}

#[derive(Debug, Serialize)]
/// Summary: complete structured report shared by human and JSON renderers.
/// 人类与 JSON 渲染器共用的完整结构化报告。
pub struct GoalReport {
    schema_version: u8,
    goal_id: String,
    actor: String,
    goal_kind: String,
    target_service: String,
    target_node: String,
    status: String,
    created_at: i64,
    finished_at: Option<i64>,
    manifest_hash: String,
    spec: JsonValue,
    result: Option<JsonValue>,
    budget: Option<BudgetReport>,
    locks: LockReport,
    approval: Option<ApprovalReport>,
    intents: Vec<IntentReport>,
    timeline: Vec<AuditReport>,
}

#[derive(Debug, Serialize)]
struct BudgetReport {
    max_actions: i64,
    max_replans: i64,
    deadline_ms: i64,
    deadline_at: i64,
    replan_cooldown: i64,
    plan_commit_window: i64,
    actions_reserved: i64,
    actions_settled: i64,
    actions_consumed: i64,
    replans_used: i64,
    last_replan_step: i64,
    plan_started_step: i64,
}

#[derive(Debug, Serialize)]
struct LockReport {
    target: LockTarget,
    acquired_at: Option<String>,
    released_at: Option<String>,
    state: &'static str,
    current: Vec<LockTarget>,
    reconciliation_events: Vec<LockReconciliation>,
}

#[derive(Debug, Serialize)]
struct LockTarget {
    service: String,
    node: String,
}

#[derive(Debug, Serialize)]
struct LockReconciliation {
    audit_id: i64,
    occurred_at: String,
    detail: JsonValue,
}

#[derive(Debug, Serialize)]
struct ApprovalReport {
    original_intent_id: String,
    continuation_intent_id: Option<String>,
    status: String,
    deadline: i64,
    updated_at: i64,
}

#[derive(Debug, Serialize)]
struct IntentReport {
    sequence: i64,
    role: String,
    criterion_index: Option<i64>,
    source_intent_id: Option<String>,
    intent_id: String,
    goal_id: String,
    actor: String,
    path: String,
    verb: String,
    target: String,
    args: JsonValue,
    before_image: JsonValue,
    inverse_args: Option<JsonValue>,
    fencing_token: u64,
    idempotency_key: String,
    idempotent: bool,
    touches_data: bool,
    deadline: u64,
    saga_step: u64,
    saga_compensation: Vec<String>,
    accepted_at: i64,
    dispatch_status: String,
    dispatched_at: Option<i64>,
    outcome: Option<OutcomeReport>,
    budget_settlement: Option<SettlementReport>,
}

#[derive(Debug, Serialize)]
struct OutcomeReport {
    status: String,
    result: Option<JsonValue>,
    reason: Option<String>,
    received_at: i64,
}

#[derive(Debug, Serialize)]
struct SettlementReport {
    settlement: String,
    settled_at: Option<i64>,
}

#[derive(Debug, Serialize)]
struct AuditReport {
    id: i64,
    occurred_at: String,
    actor: String,
    action: String,
    path: String,
    qid_path: i64,
    detail: JsonValue,
    prev_hash: Option<String>,
    severity: String,
    goal_id: Option<String>,
}

struct RawGoal {
    id: String,
    actor: String,
    goal_kind: String,
    target_service: String,
    target_node: String,
    manifest_cbor: Vec<u8>,
    manifest_hash: String,
    status: String,
    created_at: i64,
    finished_at: Option<i64>,
    result: Option<Vec<u8>>,
}

struct RawIntent {
    sequence: i64,
    role: String,
    criterion_index: Option<i64>,
    source_intent_id: Option<Vec<u8>>,
    inverse_args: Option<Vec<u8>>,
    intent_id: Vec<u8>,
    actor: String,
    path: String,
    before_image: Vec<u8>,
    encoded_intent: Vec<u8>,
    accepted_at: i64,
    dispatch_status: String,
    dispatched_at: Option<i64>,
    outcome_status: Option<String>,
    outcome_result: Option<Vec<u8>>,
    outcome_reason: Option<String>,
    outcome_received_at: Option<i64>,
    settlement: Option<String>,
    settled_at: Option<i64>,
}

/// Summary: loads one complete Goal report without using the namespace or network.
/// 不依赖命名空间或网络，加载一份完整 Goal 报告。
/// Params: database_path names an existing Hub store; goal_id is its canonical identifier.
/// database_path 指向既有 Hub 存储；goal_id 为其规范标识。
/// Errors: read-only open, SQL, stored CBOR and Intent failures are preserved.
/// 只读打开、SQL、持久 CBOR 与 Intent 失败均保留具体类别。
/// Side effects: opens SQLite read-only and reads all sections in one snapshot.
/// 副作用：以只读方式打开 SQLite，并在一个快照中读取全部报告段落。
pub fn load(database_path: &Path, goal_id: &str) -> Result<GoalReport, ShowError> {
    let mut connection = Connection::open_with_flags(
        database_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    connection.busy_timeout(Duration::from_millis(5_000))?;
    connection.execute_batch("PRAGMA query_only = ON")?;
    let transaction = connection.transaction_with_behavior(TransactionBehavior::Deferred)?;
    let goal = load_goal(&transaction, goal_id)?;
    let timeline = load_timeline(&transaction, goal_id)?;
    let report = GoalReport {
        schema_version: 1,
        goal_id: goal.id.clone(),
        actor: goal.actor.clone(),
        goal_kind: goal.goal_kind.clone(),
        target_service: goal.target_service.clone(),
        target_node: goal.target_node.clone(),
        status: goal.status.clone(),
        created_at: goal.created_at,
        finished_at: goal.finished_at,
        manifest_hash: goal.manifest_hash.clone(),
        spec: decode_json("goals.manifest_cbor", &goal.manifest_cbor)?,
        result: goal
            .result
            .as_deref()
            .map(|bytes| decode_json("goals.result", bytes))
            .transpose()?,
        budget: load_budget(&transaction, goal_id)?,
        locks: load_locks(&transaction, &goal, &timeline)?,
        approval: load_approval(&transaction, goal_id)?,
        intents: load_intents(&transaction, goal_id)?,
        timeline,
    };
    transaction.commit()?;
    Ok(report)
}

/// Summary: renders the machine-readable report as one JSON document.
/// 将机读报告渲染为一个 JSON 文档。
pub fn render_json(report: &GoalReport) -> Result<String, ShowError> {
    serde_json::to_string_pretty(report).map_err(ShowError::Json)
}

/// Summary: renders every report section as stable human-readable text.
/// 将报告的每个段落渲染为稳定的人类可读文本。
pub fn render_human(report: &GoalReport) -> Result<String, ShowError> {
    let mut output = format!(
        "Goal {}\n  status: {}\n  kind: {}\n  actor: {}\n  target: service={} node={}\n  created_at: {}\n  finished_at: {}\n  manifest_hash: {}\n",
        report.goal_id,
        report.status,
        report.goal_kind,
        report.actor,
        report.target_service,
        report.target_node,
        report.created_at,
        optional_number(report.finished_at),
        report.manifest_hash,
    );
    push_json_section(&mut output, "Spec", &report.spec)?;
    match &report.result {
        Some(result) => push_json_section(&mut output, "Terminal result", result)?,
        None => output.push_str("Terminal result:\n  null\n"),
    }
    render_budget(&mut output, report.budget.as_ref());
    render_locks(&mut output, &report.locks)?;
    render_approval(&mut output, report.approval.as_ref());
    render_intents(&mut output, &report.intents)?;
    render_timeline(&mut output, &report.timeline)?;
    Ok(output)
}

fn load_goal(connection: &Connection, goal_id: &str) -> Result<RawGoal, ShowError> {
    connection
        .query_row(
            "SELECT id, actor, goal_kind, target_service, target_node, manifest_cbor, manifest_hash, status, created_at, finished_at, result FROM goals WHERE id = ?1",
            [goal_id],
            |row| {
                Ok(RawGoal {
                    id: row.get(0)?,
                    actor: row.get(1)?,
                    goal_kind: row.get(2)?,
                    target_service: row.get(3)?,
                    target_node: row.get(4)?,
                    manifest_cbor: row.get(5)?,
                    manifest_hash: row.get(6)?,
                    status: row.get(7)?,
                    created_at: row.get(8)?,
                    finished_at: row.get(9)?,
                    result: row.get(10)?,
                })
            },
        )
        .optional()?
        .ok_or_else(|| ShowError::GoalNotFound(goal_id.to_owned()))
}

fn load_budget(connection: &Connection, goal_id: &str) -> Result<Option<BudgetReport>, ShowError> {
    let budget = connection
        .query_row(
            "SELECT max_actions, max_replans, deadline_ms, deadline_at, replan_cooldown, plan_commit_window, actions_reserved, actions_settled, replans_used, last_replan_step, plan_started_step FROM goal_budgets WHERE goal_id = ?1",
            [goal_id],
            |row| {
                let actions_reserved: i64 = row.get(6)?;
                let actions_settled: i64 = row.get(7)?;
                Ok(BudgetReport {
                    max_actions: row.get(0)?,
                    max_replans: row.get(1)?,
                    deadline_ms: row.get(2)?,
                    deadline_at: row.get(3)?,
                    replan_cooldown: row.get(4)?,
                    plan_commit_window: row.get(5)?,
                    actions_reserved,
                    actions_settled,
                    actions_consumed: actions_reserved.saturating_add(actions_settled),
                    replans_used: row.get(8)?,
                    last_replan_step: row.get(9)?,
                    plan_started_step: row.get(10)?,
                })
            },
        )
        .optional()?;
    Ok(budget)
}

fn load_locks(
    connection: &Connection,
    goal: &RawGoal,
    timeline: &[AuditReport],
) -> Result<LockReport, ShowError> {
    let mut statement = connection.prepare(
        "SELECT service, node FROM target_locks WHERE goal_id = ?1 ORDER BY service, node",
    )?;
    let current = statement
        .query_map([&goal.id], |row| {
            Ok(LockTarget {
                service: row.get(0)?,
                node: row.get(1)?,
            })
        })?
        .collect::<Result<Vec<_>, _>>()?;
    let acquired_at = timeline
        .iter()
        .find(|entry| entry.action == "goal.accepted")
        .map(|entry| entry.occurred_at.clone());
    let released_at = timeline
        .iter()
        .find(|entry| entry.action == "goal.finished")
        .map(|entry| entry.occurred_at.clone());
    let reconciliation_events = timeline
        .iter()
        .filter(|entry| entry.action == "goal.lock_reconciled")
        .map(|entry| LockReconciliation {
            audit_id: entry.id,
            occurred_at: entry.occurred_at.clone(),
            detail: entry.detail.clone(),
        })
        .collect();
    let state = if !current.is_empty() {
        "held"
    } else if goal.finished_at.is_some() {
        "released"
    } else {
        "not_recorded"
    };
    Ok(LockReport {
        target: LockTarget {
            service: goal.target_service.clone(),
            node: goal.target_node.clone(),
        },
        acquired_at,
        released_at,
        state,
        current,
        reconciliation_events,
    })
}

fn load_approval(
    connection: &Connection,
    goal_id: &str,
) -> Result<Option<ApprovalReport>, ShowError> {
    let raw = connection
        .query_row(
            "SELECT original_intent_id, continuation_intent_id, status, deadline, updated_at FROM goal_approvals WHERE goal_id = ?1",
            [goal_id],
            |row| {
                Ok((
                    row.get::<_, Vec<u8>>(0)?,
                    row.get::<_, Option<Vec<u8>>>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, i64>(3)?,
                    row.get::<_, i64>(4)?,
                ))
            },
        )
        .optional()?;
    raw.map(|(original, continuation, status, deadline, updated_at)| {
        Ok(ApprovalReport {
            original_intent_id: ulid_text("goal_approvals.original_intent_id", &original)?,
            continuation_intent_id: continuation
                .as_deref()
                .map(|bytes| ulid_text("goal_approvals.continuation_intent_id", bytes))
                .transpose()?,
            status,
            deadline,
            updated_at,
        })
    })
    .transpose()
}

fn load_intents(connection: &Connection, goal_id: &str) -> Result<Vec<IntentReport>, ShowError> {
    let mut statement = connection.prepare(
        "SELECT w.sequence, w.role, w.criterion_index, w.source_intent_id, w.inverse_args, w.intent_id, j.actor, j.path, j.before_image, j.intent, j.accepted_at, w.dispatch_status, w.dispatched_at, r.status, r.result, r.uncertain_reason, r.received_at, b.settlement, b.settled_at FROM goal_work w JOIN twrite_journal j ON j.intent_id = w.intent_id LEFT JOIN intent_responses r ON r.intent_id = w.intent_id LEFT JOIN goal_budget_reservations b ON b.intent_id = w.intent_id WHERE w.goal_id = ?1 ORDER BY w.sequence",
    )?;
    let rows = statement.query_map([goal_id], |row| {
        Ok(RawIntent {
            sequence: row.get(0)?,
            role: row.get(1)?,
            criterion_index: row.get(2)?,
            source_intent_id: row.get(3)?,
            inverse_args: row.get(4)?,
            intent_id: row.get(5)?,
            actor: row.get(6)?,
            path: row.get(7)?,
            before_image: row.get(8)?,
            encoded_intent: row.get(9)?,
            accepted_at: row.get(10)?,
            dispatch_status: row.get(11)?,
            dispatched_at: row.get(12)?,
            outcome_status: row.get(13)?,
            outcome_result: row.get(14)?,
            outcome_reason: row.get(15)?,
            outcome_received_at: row.get(16)?,
            settlement: row.get(17)?,
            settled_at: row.get(18)?,
        })
    })?;
    let mut intents = Vec::new();
    for row in rows {
        intents.push(decode_intent(row?)?);
    }
    Ok(intents)
}

fn decode_intent(raw: RawIntent) -> Result<IntentReport, ShowError> {
    let work_order = Intent::decode(&raw.encoded_intent).map_err(|source| ShowError::Intent {
        field: format!("twrite_journal.intent[{}]", raw.sequence),
        source,
    })?;
    if work_order.intent_id.as_bytes().as_slice() != raw.intent_id {
        return Err(ShowError::InvalidData(format!(
            "goal_work.intent_id does not match Intent at sequence {}",
            raw.sequence
        )));
    }
    let outcome = match (
        raw.outcome_status,
        raw.outcome_result,
        raw.outcome_reason,
        raw.outcome_received_at,
    ) {
        (Some(status), result, reason, Some(received_at)) => Some(OutcomeReport {
            result: result.as_deref().map(decode_outcome_json).transpose()?,
            status,
            reason,
            received_at,
        }),
        (None, None, None, None) => None,
        _ => {
            return Err(ShowError::InvalidData(format!(
                "partial Intent outcome at sequence {}",
                raw.sequence
            )))
        }
    };
    Ok(IntentReport {
        sequence: raw.sequence,
        role: raw.role,
        criterion_index: raw.criterion_index,
        source_intent_id: raw
            .source_intent_id
            .as_deref()
            .map(|bytes| ulid_text("goal_work.source_intent_id", bytes))
            .transpose()?,
        intent_id: work_order.intent_id.to_string(),
        goal_id: work_order.goal_id.clone(),
        actor: raw.actor,
        path: raw.path,
        verb: work_order.verb.clone(),
        target: work_order.target.clone(),
        args: decode_json("Intent.args", &work_order.args)?,
        before_image: decode_json("twrite_journal.before_image", &raw.before_image)?,
        inverse_args: raw
            .inverse_args
            .as_deref()
            .map(|bytes| decode_json("goal_work.inverse_args", bytes))
            .transpose()?,
        fencing_token: work_order.fencing_token,
        idempotency_key: work_order.idempotency_key.clone(),
        idempotent: work_order.idempotent,
        touches_data: work_order.touches_data,
        deadline: work_order.deadline,
        saga_step: work_order.saga.step,
        saga_compensation: work_order.saga.compensation.clone(),
        accepted_at: raw.accepted_at,
        dispatch_status: raw.dispatch_status,
        dispatched_at: raw.dispatched_at,
        outcome,
        budget_settlement: raw.settlement.map(|settlement| SettlementReport {
            settlement,
            settled_at: raw.settled_at,
        }),
    })
}

fn load_timeline(connection: &Connection, goal_id: &str) -> Result<Vec<AuditReport>, ShowError> {
    let goal_path = format!("/goal/{goal_id}");
    let mut statement = connection.prepare(
        "SELECT id, occurred_at, actor, action, path, qid_path, detail, prev_hash, severity, goal_id FROM audit WHERE goal_id = ?1 OR (goal_id IS NULL AND (path = ?2 OR path LIKE ?3)) ORDER BY id",
    )?;
    let rows = statement.query_map([goal_id, &goal_path, &format!("{goal_path}/%")], |row| {
        Ok((
            row.get::<_, i64>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, String>(4)?,
            row.get::<_, i64>(5)?,
            row.get::<_, Vec<u8>>(6)?,
            row.get::<_, Option<Vec<u8>>>(7)?,
            row.get::<_, String>(8)?,
            row.get::<_, Option<String>>(9)?,
        ))
    })?;
    let mut timeline = Vec::new();
    for row in rows {
        let (
            id,
            occurred_at,
            actor,
            action,
            path,
            qid_path,
            detail,
            prev_hash,
            severity,
            associated_goal_id,
        ) = row?;
        timeline.push(AuditReport {
            id,
            occurred_at,
            actor,
            action,
            path,
            qid_path,
            detail: decode_json(&format!("audit.detail[{id}]"), &detail)?,
            prev_hash: prev_hash.as_deref().map(hex_bytes),
            severity,
            goal_id: associated_goal_id,
        });
    }
    Ok(timeline)
}

fn decode_outcome_json(bytes: &[u8]) -> Result<JsonValue, ShowError> {
    if bytes.is_empty() {
        // NOTE: an empty successful output is valid and remains distinguishable
        // from an explicit CBOR null. 空成功输出合法，且须与显式 CBOR null 区分。
        cbor_to_json(CborValue::Bytes(Vec::new()), "intent_responses.result")
    } else {
        decode_json("intent_responses.result", bytes)
    }
}

fn decode_json(field: &str, bytes: &[u8]) -> Result<JsonValue, ShowError> {
    let value = fouettes_proto::decode(bytes).map_err(|source| ShowError::Cbor {
        field: field.to_owned(),
        source,
    })?;
    cbor_to_json(value, field)
}

fn cbor_to_json(value: CborValue, field: &str) -> Result<JsonValue, ShowError> {
    match value {
        CborValue::Uint(value) => Ok(JsonValue::Number(value.into())),
        CborValue::Nint(value) if value <= i64::MAX as u64 => {
            Ok(JsonValue::Number((-1 - value as i64).into()))
        }
        CborValue::Nint(value) => Ok(JsonValue::String((-1 - i128::from(value)).to_string())),
        CborValue::Bytes(bytes) => {
            let mut object = JsonMap::new();
            object.insert("$hex".to_owned(), JsonValue::String(hex_bytes(&bytes)));
            Ok(JsonValue::Object(object))
        }
        CborValue::Text(value) => Ok(JsonValue::String(value)),
        CborValue::Array(values) => values
            .into_iter()
            .map(|value| cbor_to_json(value, field))
            .collect::<Result<Vec<_>, _>>()
            .map(JsonValue::Array),
        CborValue::Map(entries)
            if entries
                .iter()
                .all(|(key, _)| matches!(key, CborValue::Text(_))) =>
        {
            let mut object = JsonMap::new();
            for (key, value) in entries {
                match key {
                    CborValue::Text(key) => {
                        object.insert(key, cbor_to_json(value, field)?);
                    }
                    _ => {
                        return Err(ShowError::InvalidData(format!(
                            "non-text map key in {field}"
                        )))
                    }
                }
            }
            Ok(JsonValue::Object(object))
        }
        CborValue::Map(entries) => entries
            .into_iter()
            .map(|(key, value)| {
                let mut pair = JsonMap::new();
                pair.insert("key".to_owned(), cbor_to_json(key, field)?);
                pair.insert("value".to_owned(), cbor_to_json(value, field)?);
                Ok(JsonValue::Object(pair))
            })
            .collect::<Result<Vec<_>, _>>()
            .map(JsonValue::Array),
        CborValue::Tag(tag, value) => {
            let mut object = JsonMap::new();
            object.insert("tag".to_owned(), JsonValue::Number(tag.into()));
            object.insert("value".to_owned(), cbor_to_json(*value, field)?);
            Ok(JsonValue::Object(object))
        }
        CborValue::Float(value) => JsonNumber::from_f64(value)
            .map(JsonValue::Number)
            .ok_or_else(|| ShowError::InvalidData(format!("non-finite float in {field}"))),
        CborValue::Bool(value) => Ok(JsonValue::Bool(value)),
        CborValue::Null => Ok(JsonValue::Null),
        CborValue::Undefined => {
            let mut object = JsonMap::new();
            object.insert("$undefined".to_owned(), JsonValue::Bool(true));
            Ok(JsonValue::Object(object))
        }
        CborValue::Simple(value) => {
            let mut object = JsonMap::new();
            object.insert("$simple".to_owned(), JsonValue::Number(value.into()));
            Ok(JsonValue::Object(object))
        }
    }
}

fn ulid_text(field: &str, bytes: &[u8]) -> Result<String, ShowError> {
    let bytes: [u8; 16] = bytes
        .try_into()
        .map_err(|_| ShowError::InvalidData(format!("{field} must contain 16 bytes")))?;
    Ok(Ulid::from_bytes(bytes).to_string())
}

fn hex_bytes(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut encoded = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        encoded.push(char::from(HEX[usize::from(byte >> 4)]));
        encoded.push(char::from(HEX[usize::from(byte & 0x0f)]));
    }
    encoded
}

fn optional_number(value: Option<i64>) -> String {
    value.map_or_else(|| "null".to_owned(), |value| value.to_string())
}

fn push_json_section(output: &mut String, title: &str, value: &JsonValue) -> Result<(), ShowError> {
    output.push_str(title);
    output.push_str(":\n");
    push_indented_json(output, value)
}

fn push_indented_json(output: &mut String, value: &JsonValue) -> Result<(), ShowError> {
    let encoded = serde_json::to_string_pretty(value)?;
    for line in encoded.lines() {
        output.push_str("  ");
        output.push_str(line);
        output.push('\n');
    }
    Ok(())
}

fn render_budget(output: &mut String, budget: Option<&BudgetReport>) {
    output.push_str("Budget:\n");
    match budget {
        Some(budget) => output.push_str(&format!(
            "  actions: consumed={} settled={} in_flight={} max={}\n  replans: used={} max={} last_step={} plan_started_step={}\n  deadline_at: {}\n  deadline_ms: {}\n  replan_cooldown: {}\n  plan_commit_window: {}\n",
            budget.actions_consumed,
            budget.actions_settled,
            budget.actions_reserved,
            budget.max_actions,
            budget.replans_used,
            budget.max_replans,
            budget.last_replan_step,
            budget.plan_started_step,
            budget.deadline_at,
            budget.deadline_ms,
            budget.replan_cooldown,
            budget.plan_commit_window,
        )),
        None => output.push_str("  null\n"),
    }
}

fn render_locks(output: &mut String, locks: &LockReport) -> Result<(), ShowError> {
    output.push_str(&format!(
        "Locks:\n  target: service={} node={}\n  state: {}\n  acquired_at: {}\n  released_at: {}\n",
        locks.target.service,
        locks.target.node,
        locks.state,
        locks.acquired_at.as_deref().unwrap_or("null"),
        locks.released_at.as_deref().unwrap_or("null"),
    ));
    for current in &locks.current {
        output.push_str(&format!(
            "  current: service={} node={}\n",
            current.service, current.node
        ));
    }
    for event in &locks.reconciliation_events {
        output.push_str(&format!(
            "  reconciliation: audit_id={} occurred_at={}\n",
            event.audit_id, event.occurred_at
        ));
        push_indented_json(output, &event.detail)?;
    }
    Ok(())
}

fn render_approval(output: &mut String, approval: Option<&ApprovalReport>) {
    output.push_str("Approval gate:\n");
    match approval {
        Some(approval) => output.push_str(&format!(
            "  status: {}\n  original_intent_id: {}\n  continuation_intent_id: {}\n  deadline: {}\n  updated_at: {}\n",
            approval.status,
            approval.original_intent_id,
            approval.continuation_intent_id.as_deref().unwrap_or("null"),
            approval.deadline,
            approval.updated_at,
        )),
        None => output.push_str("  null\n"),
    }
}

fn render_intents(output: &mut String, intents: &[IntentReport]) -> Result<(), ShowError> {
    output.push_str("Intents:\n");
    for intent in intents {
        output.push_str(&format!(
            "  [{}] {} intent={}\n    verb={} target={}\n    accepted_at={} dispatch={} dispatched_at={}\n    fencing_token={} deadline={} idempotency_key={}\n",
            intent.sequence,
            intent.role,
            intent.intent_id,
            intent.verb,
            intent.target,
            intent.accepted_at,
            intent.dispatch_status,
            optional_number(intent.dispatched_at),
            intent.fencing_token,
            intent.deadline,
            intent.idempotency_key,
        ));
        if let Some(index) = intent.criterion_index {
            output.push_str(&format!("    criterion_index={index}\n"));
        }
        if let Some(source) = &intent.source_intent_id {
            output.push_str(&format!("    source_intent_id={source}\n"));
        }
        output.push_str("    args:\n");
        push_indented_json(output, &intent.args)?;
        output.push_str("    before_image:\n");
        push_indented_json(output, &intent.before_image)?;
        if let Some(inverse_args) = &intent.inverse_args {
            output.push_str("    inverse_args:\n");
            push_indented_json(output, inverse_args)?;
        }
        if let Some(outcome) = &intent.outcome {
            output.push_str(&format!(
                "    outcome: status={} received_at={} reason={}\n",
                outcome.status,
                outcome.received_at,
                outcome.reason.as_deref().unwrap_or("null"),
            ));
            if let Some(result) = &outcome.result {
                push_indented_json(output, result)?;
            }
        } else {
            output.push_str("    outcome: null\n");
        }
        if let Some(settlement) = &intent.budget_settlement {
            output.push_str(&format!(
                "    budget: settlement={} settled_at={}\n",
                settlement.settlement,
                optional_number(settlement.settled_at),
            ));
        }
    }
    Ok(())
}

fn render_timeline(output: &mut String, timeline: &[AuditReport]) -> Result<(), ShowError> {
    output.push_str("Timeline:\n");
    for entry in timeline {
        output.push_str(&format!(
            "  [{}] {} {} {} actor={}\n    path={} qid_path={} goal_id={}\n",
            entry.id,
            entry.occurred_at,
            entry.severity,
            entry.action,
            entry.actor,
            entry.path,
            entry.qid_path,
            entry.goal_id.as_deref().unwrap_or("null"),
        ));
        if let Some(prev_hash) = &entry.prev_hash {
            output.push_str(&format!("    prev_hash={prev_hash}\n"));
        }
        push_indented_json(output, &entry.detail)?;
    }
    Ok(())
}
