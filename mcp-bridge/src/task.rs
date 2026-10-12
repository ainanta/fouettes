use std::fmt;

use fouettes_proto::Ulid;
use serde_json::{Number, Value};
use time::format_description::well_known::Rfc3339;
use time::OffsetDateTime;

const GOAL_TASK_TTL_MS: u64 = 7 * 24 * 60 * 60 * 1000;

/// Summary: durable Hub work identifier used as an opaque MCP task handle.
/// 用作 MCP 不透明任务句柄的持久 Hub 工作标识。
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum TaskId {
    Goal(String),
    Intent([u8; 16]),
}

impl TaskId {
    /// Summary: parses the versioned handle without consulting mutable bridge state.
    /// 解析带版本的句柄，不查询桥的可变状态。
    pub fn parse(input: &str) -> Result<Self, String> {
        if let Some(identifier) = input.strip_prefix("goal:") {
            let parsed = Ulid::parse(identifier).map_err(|error| error.to_string())?;
            if parsed.to_string() != identifier {
                return Err("goal task identifier is not canonical".to_owned());
            }
            return Ok(Self::Goal(identifier.to_owned()));
        }
        if let Some(identifier) = input.strip_prefix("intent:") {
            if identifier.len() != 32
                || !identifier
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
            {
                return Err("intent task identifier must be 32 lowercase hex digits".to_owned());
            }
            let mut bytes = [0_u8; 16];
            for (index, byte) in bytes.iter_mut().enumerate() {
                let offset = index * 2;
                *byte = u8::from_str_radix(&identifier[offset..offset + 2], 16)
                    .map_err(|_| "invalid intent task identifier".to_owned())?;
            }
            return Ok(Self::Intent(bytes));
        }
        Err("unknown task identifier kind".to_owned())
    }

    pub fn intent(identifier: [u8; 16]) -> Self {
        Self::Intent(identifier)
    }

    pub fn status_path(&self) -> String {
        match self {
            Self::Goal(identifier) => format!("/goal/{identifier}/status"),
            Self::Intent(identifier) => format!("/intent/{}/status", hex(identifier)),
        }
    }

    pub fn events_path(&self) -> String {
        match self {
            Self::Goal(identifier) => format!("/goal/{identifier}/events"),
            Self::Intent(identifier) => format!("/intent/{}/events", hex(identifier)),
        }
    }

    pub fn result_path(&self) -> Option<String> {
        match self {
            Self::Goal(identifier) => Some(format!("/goal/{identifier}/result")),
            Self::Intent(_) => None,
        }
    }

    pub fn approval_path(&self, goal_id: &str) -> String {
        format!("/goal/{goal_id}/ctl/approve-rollback")
    }

    pub fn created_at(&self) -> Result<String, String> {
        let timestamp = match self {
            Self::Goal(identifier) => Ulid::parse(identifier)
                .map_err(|error| error.to_string())?
                .timestamp_ms(),
            Self::Intent(identifier) => identifier[..6]
                .iter()
                .fold(0_u64, |value, byte| (value << 8) | u64::from(*byte)),
        };
        let nanoseconds = i128::from(timestamp)
            .checked_mul(1_000_000)
            .ok_or_else(|| "task timestamp overflow".to_owned())?;
        OffsetDateTime::from_unix_timestamp_nanos(nanoseconds)
            .map_err(|error| error.to_string())?
            .format(&Rfc3339)
            .map_err(|error| error.to_string())
    }

    pub fn ttl_ms(&self) -> Value {
        match self {
            Self::Goal(_) => Value::Number(Number::from(GOAL_TASK_TTL_MS)),
            Self::Intent(_) => Value::Null,
        }
    }
}

impl fmt::Display for TaskId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Goal(identifier) => write!(formatter, "goal:{identifier}"),
            Self::Intent(identifier) => write!(formatter, "intent:{}", hex(identifier)),
        }
    }
}

/// Summary: lifecycle category derived only from fresh Hub state.
/// 仅从实时 Hub 状态派生的生命周期类别。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Lifecycle {
    Working,
    InputRequired,
    Completed,
    Failed,
}

pub fn map_goal_lifecycle(state: &str, awaiting_approval: bool) -> Lifecycle {
    if awaiting_approval || state == "awaiting-approval" {
        return Lifecycle::InputRequired;
    }
    match state {
        "success" => Lifecycle::Completed,
        "failed" | "failed-unresolved" | "failed-rolled-back" | "uncertain" => Lifecycle::Failed,
        _ => Lifecycle::Working,
    }
}

pub fn map_intent_lifecycle(state: &str, awaiting_approval: bool) -> Lifecycle {
    if awaiting_approval {
        return Lifecycle::InputRequired;
    }
    match state {
        "result" => Lifecycle::Completed,
        "failure" | "uncertain" | "rejected" => Lifecycle::Failed,
        _ => Lifecycle::Working,
    }
}

pub fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut output = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        output.push(char::from(DIGITS[(byte >> 4) as usize]));
        output.push(char::from(DIGITS[(byte & 0x0F) as usize]));
    }
    output
}

#[cfg(test)]
mod tests {
    use super::*;

    const GOAL_ID: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAV";

    #[test]
    fn task_id_when_round_tripped_preserves_kind_and_paths() {
        let goal = TaskId::parse(&format!("goal:{GOAL_ID}")).expect("parse goal task");
        assert_eq!(goal.status_path(), format!("/goal/{GOAL_ID}/status"));
        assert_eq!(goal.events_path(), format!("/goal/{GOAL_ID}/events"));
        assert_eq!(goal.to_string(), format!("goal:{GOAL_ID}"));
        assert_eq!(goal.ttl_ms(), Value::from(GOAL_TASK_TTL_MS));

        let intent =
            TaskId::parse("intent:000102030405060708090a0b0c0d0e0f").expect("parse intent task");
        assert_eq!(
            intent.status_path(),
            "/intent/000102030405060708090a0b0c0d0e0f/status"
        );
        assert_eq!(intent.ttl_ms(), Value::Null);
    }

    #[test]
    fn lifecycle_when_goal_requires_approval_takes_precedence() {
        assert_eq!(
            map_goal_lifecycle("awaiting-approval", true),
            Lifecycle::InputRequired
        );
        assert_eq!(map_goal_lifecycle("success", false), Lifecycle::Completed);
        assert_eq!(
            map_goal_lifecycle("failed-rolled-back", false),
            Lifecycle::Failed
        );
        assert_eq!(map_goal_lifecycle("running", false), Lifecycle::Working);
    }

    #[test]
    fn lifecycle_when_intent_is_terminal_maps_result_and_failure() {
        assert_eq!(map_intent_lifecycle("result", false), Lifecycle::Completed);
        assert_eq!(map_intent_lifecycle("failure", false), Lifecycle::Failed);
        assert_eq!(map_intent_lifecycle("accepted", false), Lifecycle::Working);
        assert_eq!(
            map_intent_lifecycle("failure", true),
            Lifecycle::InputRequired
        );
    }
}
