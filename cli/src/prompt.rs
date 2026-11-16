//! Read-only registry loading and deterministic Markdown prompt-card rendering.
//! 只读注册表加载与确定性 Markdown 提示词卡片渲染。

use std::path::Path;
use std::time::Duration;

use fouettes_config::DEFAULT_BRIDGE_VERB_CACHE_TTL_MS;
use fouettes_proto::CborError;
use rusqlite::{Connection, OpenFlags};

use crate::cbor_json;

const VISIBLE_VERBS_QUERY: &str = include_str!("../../hub/priv/queries/verbs_for_node_class.sql");

/// Summary: failures encountered while loading or rendering prompt cards.
/// 加载或渲染提示词卡片时的失败类别。
#[derive(Debug)]
pub enum PromptError {
    /// SQLite rejected the read-only connection or shared visibility query.
    /// SQLite 拒绝只读连接或共享可见性查询。
    Sql(rusqlite::Error),
    /// A registered request schema is not one complete deterministic CBOR item.
    /// 已注册的请求 schema 不是一个完整的确定性 CBOR 项。
    Schema {
        /// Stable verb name used in diagnostics. 诊断中使用的稳定动词名。
        verb: String,
        /// Strict decoder rejection. 严格解码器的拒绝原因。
        source: CborError,
    },
    /// A stored schema cannot be represented by the lossless JSON projection.
    /// 持久化 schema 无法表示为无损 JSON 投影。
    InvalidData(String),
    /// JSON string or schema serialization failed. JSON 字符串或 schema 序列化失败。
    Json(serde_json::Error),
}

impl std::fmt::Display for PromptError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Sql(error) => write!(formatter, "could not read hub store: {error}"),
            Self::Schema { verb, source } => {
                write!(
                    formatter,
                    "invalid request schema for verb {verb}: {source}"
                )
            }
            Self::InvalidData(message) => write!(formatter, "invalid stored data: {message}"),
            Self::Json(error) => write!(formatter, "could not render prompt cards: {error}"),
        }
    }
}

impl std::error::Error for PromptError {}

impl From<rusqlite::Error> for PromptError {
    fn from(error: rusqlite::Error) -> Self {
        Self::Sql(error)
    }
}

impl From<serde_json::Error> for PromptError {
    fn from(error: serde_json::Error) -> Self {
        Self::Json(error)
    }
}

/// Summary: non-secret registration fields needed by one prompt card.
/// 单张提示词卡片所需的非机密注册字段。
#[derive(Debug, Eq, PartialEq)]
pub struct VerbCard {
    name: String,
    applies_to: String,
    request_schema: Vec<u8>,
    preconditions: String,
    inverse: String,
    timeout_ms: i64,
    policy_default: String,
    idempotent: i64,
}

/// Summary: loads the complete class-visible card input through the Hub's shared SQL.
/// 通过 Hub 共享 SQL 加载某个类别可见的完整卡片输入。
/// Params: database_path must name an existing Hub store; node_class is matched as a complete token.
/// database_path 必须指向既有 Hub 存储；node_class 按完整类别标记匹配。
/// Returns: registrations in stable ascending name order; no matches returns an empty vector.
/// 按名称稳定升序返回注册项；无匹配时返回空向量。
/// Errors: read-only open and SQLite failures are preserved; missing files are never created.
/// 只读打开与 SQLite 失败均保留具体类别；绝不创建缺失文件。
/// Invariants: namespace discovery and prompt rendering execute the same SQL resource.
/// 不变量：命名空间发现与提示词渲染执行同一 SQL 资源。
/// Side effects: opens SQLite read-only and executes one fresh query without caching rows.
/// 副作用：以只读方式打开 SQLite 并执行一次新查询，不缓存记录。
pub fn load(database_path: &Path, node_class: &str) -> Result<Vec<VerbCard>, PromptError> {
    let connection = Connection::open_with_flags(
        database_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    connection.busy_timeout(Duration::from_millis(5_000))?;
    connection.execute_batch("PRAGMA query_only = ON")?;
    let mut statement = connection.prepare(VISIBLE_VERBS_QUERY)?;
    let rows = statement.query_map([node_class], |row| {
        Ok(VerbCard {
            name: row.get(0)?,
            applies_to: row.get(1)?,
            request_schema: row.get(2)?,
            preconditions: row.get(3)?,
            inverse: row.get(4)?,
            timeout_ms: row.get(5)?,
            policy_default: row.get(6)?,
            idempotent: row.get(7)?,
        })
    })?;
    rows.collect::<Result<Vec<_>, _>>()
        .map_err(PromptError::Sql)
}

/// Summary: renders one deterministic Markdown document containing all visible cards.
/// 将可见卡片渲染为一份确定性的 Markdown 文档。
/// Params: cards are emitted in input order; callers use `load` for registry name ordering.
/// cards 按输入顺序输出；调用方通过 `load` 获得注册表名称顺序。
/// Returns: a UTF-8 document with one trailing newline, including an explicit empty-set message.
/// 返回以单个换行结尾的 UTF-8 文档；空集合也包含明确说明。
/// Errors: malformed stored CBOR and JSON projection failures reject the whole document.
/// 非法持久化 CBOR 与 JSON 投影失败会拒绝整份文档。
/// Invariants: the template lives only here; ttlMs applies to verb listings, never live status.
/// 不变量：模板只存在于此；ttlMs 仅用于动词清单，绝不用于实时状态。
/// Side effects: none. 无副作用。
pub fn render(node_class: &str, cards: &[VerbCard]) -> Result<String, PromptError> {
    let mut output = format!("# Verb cards for {}\n", quote(node_class)?);
    if cards.is_empty() {
        output.push_str(&format!(
            "\nNo verbs are registered for node class {}.\n",
            quote(node_class)?
        ));
        return Ok(output);
    }
    for card in cards {
        let schema = decode_schema(card)?;
        output.push_str(&format!(
            "\n## {}\n\n- verb: {}\n- applies_to: {}\n- parameters: {}\n- preconditions: {}\n- inverse: {}\n- timeout_ms: {}\n- policy_default: {}\n- idempotent: {}\n- ttlMs: {}\n- cache: verb directory listings only; status and task results use ttlMs=0\n",
            quote(&card.name)?,
            quote(&card.name)?,
            quote(&card.applies_to)?,
            serde_json::to_string(&schema)?,
            quote(&card.preconditions)?,
            quote(&card.inverse)?,
            card.timeout_ms,
            quote(&card.policy_default)?,
            card.idempotent,
            DEFAULT_BRIDGE_VERB_CACHE_TTL_MS,
        ));
    }
    Ok(output)
}

/// Summary: renders class-visible cards as one structured JSON document.
/// 将类别可见卡片渲染为一份结构化 JSON 文档。
/// Errors: malformed stored CBOR and JSON projection failures reject the whole document.
/// 非法持久化 CBOR 与 JSON 投影失败会拒绝整份文档。
/// Invariants: JSON and Markdown projections consume the same registry rows and field values.
/// 不变量：JSON 与 Markdown 投影使用相同注册表行与字段值。
/// Side effects: none. 无副作用。
pub fn render_json(node_class: &str, cards: &[VerbCard]) -> Result<String, PromptError> {
    let cards = cards
        .iter()
        .map(JsonCard::from_card)
        .collect::<Result<Vec<_>, _>>()?;
    serde_json::to_string_pretty(&PromptDocument { node_class, cards }).map_err(PromptError::Json)
}

#[derive(serde::Serialize)]
struct PromptDocument<'a> {
    node_class: &'a str,
    cards: Vec<JsonCard<'a>>,
}

#[derive(serde::Serialize)]
struct JsonCard<'a> {
    verb: &'a str,
    applies_to: &'a str,
    parameters: serde_json::Value,
    preconditions: &'a str,
    inverse: &'a str,
    timeout_ms: i64,
    policy_default: &'a str,
    idempotent: i64,
    #[serde(rename = "ttlMs")]
    ttl_ms: u64,
    cache: &'static str,
}

impl<'a> JsonCard<'a> {
    fn from_card(card: &'a VerbCard) -> Result<Self, PromptError> {
        Ok(Self {
            verb: &card.name,
            applies_to: &card.applies_to,
            parameters: decode_schema(card)?,
            preconditions: &card.preconditions,
            inverse: &card.inverse,
            timeout_ms: card.timeout_ms,
            policy_default: &card.policy_default,
            idempotent: card.idempotent,
            ttl_ms: DEFAULT_BRIDGE_VERB_CACHE_TTL_MS,
            cache: "verb directory listings only; status and task results use ttlMs=0",
        })
    }
}

fn decode_schema(card: &VerbCard) -> Result<serde_json::Value, PromptError> {
    let schema =
        fouettes_proto::decode(&card.request_schema).map_err(|source| PromptError::Schema {
            verb: card.name.clone(),
            source,
        })?;
    cbor_json::to_json(schema, "verbs.request_schema").map_err(PromptError::InvalidData)
}

fn quote(value: &str) -> Result<String, PromptError> {
    serde_json::to_string(value).map_err(PromptError::Json)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn card(name: &str, idempotent: i64) -> VerbCard {
        VerbCard {
            name: name.to_owned(),
            applies_to: "svc".to_owned(),
            request_schema: fouettes_proto::encode(&fouettes_proto::Value::Map(vec![(
                fouettes_proto::Value::Text("message".to_owned()),
                fouettes_proto::Value::Text("text".to_owned()),
            )])),
            preconditions: "ready".to_owned(),
            inverse: "svc.rollback".to_owned(),
            timeout_ms: 30_000,
            policy_default: "rollback".to_owned(),
            idempotent,
        }
    }

    #[test]
    fn render_when_cards_exist_includes_every_registry_field() {
        let rendered = render("prod", &[card("svc.deploy", 0)]).expect("render card");
        assert_eq!(
            rendered,
            "# Verb cards for \"prod\"\n\n## \"svc.deploy\"\n\n- verb: \"svc.deploy\"\n- applies_to: \"svc\"\n- parameters: {\"message\":\"text\"}\n- preconditions: \"ready\"\n- inverse: \"svc.rollback\"\n- timeout_ms: 30000\n- policy_default: \"rollback\"\n- idempotent: 0\n- ttlMs: 30000\n- cache: verb directory listings only; status and task results use ttlMs=0\n"
        );
    }

    #[test]
    fn render_when_class_has_no_verbs_explains_empty_set() {
        assert_eq!(
            render("prod", &[]).expect("render empty set"),
            "# Verb cards for \"prod\"\n\nNo verbs are registered for node class \"prod\".\n"
        );
    }

    #[test]
    fn render_when_schema_is_invalid_rejects_document() {
        let mut invalid = card("svc.bad", 1);
        invalid.request_schema = vec![0xff];
        assert!(matches!(
            render("prod", &[invalid]),
            Err(PromptError::Schema { verb, .. }) if verb == "svc.bad"
        ));
    }

    #[test]
    fn render_when_strings_contain_markup_escapes_line_structure() {
        let mut unusual = card("svc.deploy\n## injected", 1);
        unusual.preconditions = "ready\n- forged".to_owned();
        let rendered = render("prod\"#", &[unusual]).expect("render escaped card");
        assert!(rendered.contains("# Verb cards for \"prod\\\"#\""));
        assert!(rendered.contains("svc.deploy\\n## injected"));
        assert!(rendered.contains("ready\\n- forged"));
        assert_eq!(
            rendered
                .lines()
                .filter(|line| *line == "## injected")
                .count(),
            0
        );
    }
}
