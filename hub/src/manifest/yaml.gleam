//// Positional YAML syntax tree at the infrastructure/schema boundary.
//// 基础设施与 schema 边界上的带位置 YAML 语法树。

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/list
import gleam/result
import gleam/string

/// Summary: source position and parser diagnostic without source-content disclosure.
/// 不披露源内容的源位置与解析诊断。
pub type YamlError {
  YamlError(line: Int, column: Int, message: String)
}

/// Summary: one located YAML node.
/// 一个带位置的 YAML 节点。
pub type Node {
  Node(line: Int, column: Int, kind: NodeKind)
}

/// Summary: YAML data retained for schema validation.
/// 保留供 schema 校验的 YAML 数据。
pub type NodeKind {
  Map(List(#(Node, Node)))
  Sequence(List(Node))
  Text(String)
  Integer(Int)
  Float(Float)
  Boolean(Bool)
  Null
  Unsupported(String)
}

@external(erlang, "manifest_yaml_ffi", "parse")
fn parse_raw(source: String) -> Result(List(Dynamic), YamlError)

/// Summary: parses exactly one YAML document into located nodes.
/// 将恰好一个 YAML 文档解析为带位置节点。
/// Errors: rejects syntax failures, empty or multiple documents, excessive nesting,
/// unsupported nodes and invalid infrastructure output with line/column diagnostics.
/// 语法失败、空文档、多文档、过深嵌套、不支持的节点及非法基础设施输出均返回带行列的诊断。
pub fn parse(source: String) -> Result(Node, YamlError) {
  use documents <- result.try(parse_documents(source))
  case documents {
    [] -> Error(YamlError(1, 1, "expected one YAML document, found none"))
    [document, ..rest] -> {
      use node <- result.try(decode_document(document))
      case rest {
        [] -> Ok(node)
        [second, ..] -> {
          use second_node <- result.try(decode_document(second))
          Error(YamlError(
            second_node.line,
            second_node.column,
            "expected exactly one YAML document",
          ))
        }
      }
    }
  }
}

fn parse_documents(source: String) -> Result(List(Dynamic), YamlError) {
  case parse_raw(source) {
    Ok(documents) -> Ok(documents)
    Error(original_error) -> {
      let normalized = normalize_implicit_null_flow_items(source)
      case normalized == source {
        True -> Error(original_error)
        False ->
          case parse_raw(normalized) {
            Ok(documents) -> Ok(documents)
            Error(_) -> Error(original_error)
          }
      }
    }
  }
}

// NOTE: compatibility: yamerl 0.10.0 fails when a standalone block-sequence
// flow map with one implicit null value is followed by dedent. Retry only after
// the original input fails, using an explicit null with identical YAML semantics.
// 兼容性：yamerl 0.10.0 在独立成行的单隐式 null flow map 块序列项后退避时失败。
// 仅在原输入失败后重试，改写为 YAML 语义完全相同的显式 null。
fn normalize_implicit_null_flow_items(source: String) -> String {
  source
  |> string.split("\n")
  |> list.map(normalize_implicit_null_flow_item)
  |> string.join("\n")
}

fn normalize_implicit_null_flow_item(line: String) -> String {
  let content = string.trim_start(line)
  let indentation = string.drop_end(line, string.length(content))
  let item = string.trim_end(content)
  let trailing = string.drop_start(content, string.length(item))
  case implicit_null_key(item) {
    Ok(key) -> indentation <> "- { " <> key <> ": null }" <> trailing
    Error(Nil) -> line
  }
}

fn implicit_null_key(item: String) -> Result(String, Nil) {
  case string.starts_with(item, "- {") && string.ends_with(item, "}") {
    False -> Error(Nil)
    True -> {
      let key =
        item
        |> string.drop_start(3)
        |> string.drop_end(1)
        |> string.trim
      case key != "" && plain_implicit_null_key(key) {
        True -> Ok(key)
        False -> Error(Nil)
      }
    }
  }
}

fn plain_implicit_null_key(key: String) -> Bool {
  !string.contains(key, " ")
  && !string.contains(key, "\t")
  && !string.contains(key, ":")
  && !string.contains(key, "{")
  && !string.contains(key, "}")
  && !string.contains(key, "[")
  && !string.contains(key, "]")
  && !string.contains(key, ",")
  && !string.contains(key, "#")
  && !string.contains(key, "\"")
  && !string.contains(key, "'")
}

fn decode_document(document: Dynamic) -> Result(Node, YamlError) {
  decode.run(document, node_decoder())
  |> result.map_error(fn(_) { YamlError(1, 1, "invalid YAML parser output") })
}

fn node_decoder() -> Decoder(Node) {
  decode.recursive(fn() {
    use tag <- decode.subfield([0], decode.string)
    use line <- decode.subfield([1], decode.int)
    use column <- decode.subfield([2], decode.int)
    kind_decoder(tag)
    |> decode.map(fn(kind) { Node(line:, column:, kind:) })
  })
}

fn kind_decoder(tag: String) -> Decoder(NodeKind) {
  case tag {
    "map" ->
      decode.at([3], decode.list(pair_decoder()))
      |> decode.map(Map)
    "seq" ->
      decode.at([3], decode.list(node_decoder()))
      |> decode.map(Sequence)
    "str" -> decode.at([3], decode.string) |> decode.map(Text)
    "int" -> decode.at([3], decode.int) |> decode.map(Integer)
    "float" -> decode.at([3], decode.float) |> decode.map(Float)
    "bool" -> decode.at([3], decode.bool) |> decode.map(Boolean)
    "null" -> decode.success(Null)
    _ -> decode.at([3], decode.string) |> decode.map(Unsupported)
  }
}

fn pair_decoder() -> Decoder(#(Node, Node)) {
  use key <- decode.subfield([0], node_decoder())
  use value <- decode.subfield([1], node_decoder())
  decode.success(#(key, value))
}
