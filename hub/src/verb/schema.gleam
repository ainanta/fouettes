//// Deterministic-CBOR argument validation for the M0 compiled-schema subset.
//// 面向 M0 schema 编译物子集的确定性 CBOR 参数校验。
////
//// Pure validation only: schemas and arguments are data, never executable code.
//// 仅做纯校验：schema 与参数都是数据，绝不作为可执行代码处理。

import cbor_gleam as cbor
import gleam/int
import gleam/list
import gleam/result

const max_validation_depth = 64

/// Summary: schema decoding, schema structure, or argument matching failures.
/// schema 解码、schema 结构或参数匹配失败类别。
pub type SchemaError {
  /// The compiled schema is not one complete deterministic-CBOR item.
  /// schema 编译物不是一个完整的确定性 CBOR 项。
  SchemaMalformed(error: cbor.CborError)
  /// The schema uses syntax outside the closed M0 subset.
  /// schema 使用了封闭 M0 子集之外的语法。
  InvalidSchema(reason: String)
  /// The decoded argument does not match the schema at the given value path.
  /// 解码后的参数在给定值路径上不符合 schema。
  ArgumentMismatch(path: String, expected: String)
}

/// Summary: validates one decoded argument against a compiled schema.
/// 使用 schema 编译物校验一个已解码参数。
/// Params: schema_bytes must be deterministic CBOR; argument must come from the
/// strict project decoder. schema_bytes 必须为确定性 CBOR；argument 必须来自严格解码器。
/// Errors: rejects malformed/unknown schema constructs and any missing, extra,
/// or wrongly typed argument field. 拒绝非法或未知 schema，以及缺字段、多字段或类型错误。
pub fn validate(
  schema_bytes schema_bytes: BitArray,
  argument argument: cbor.Value,
) -> Result(Nil, SchemaError) {
  use schema <- result.try(
    cbor.decode(schema_bytes) |> result.map_error(SchemaMalformed),
  )
  use _ <- result.try(
    validate_definition(schema) |> result.map_error(InvalidSchema),
  )
  use _ <- result.try(validate_value(schema, argument, "$", 0))
  Ok(Nil)
}

/// Summary: validates every branch of one decoded schema before any argument matching.
/// 在参数匹配前校验已解码 schema 的全部分支。
/// Params: schema is one value from the strict deterministic-CBOR decoder.
/// schema 为严格确定性 CBOR 解码器产出的一个值。
/// Returns: Nil only when tuple items, choices, array items and record fields all
/// belong to the closed M0 subset. 仅当 tuple、choice、array 与 record 的
/// 全部子 schema 均属于封闭 M0 子集时返回 Nil。
/// Errors: returns a stable reason for empty choices, non-text record keys or excess depth.
/// 空 choice、非文本 record 键或过深嵌套返回稳定原因。
/// Invariants: invalid branches are rejected even when no argument would select them.
/// 即使参数不会选择某非法分支，也照样拒绝该分支。
/// Side effects: none. 无副作用。
pub fn validate_definition(schema: cbor.Value) -> Result(Nil, String) {
  validate_definition_at(schema, 0)
}

fn validate_definition_at(
  schema: cbor.Value,
  depth: Int,
) -> Result(Nil, String) {
  case depth >= max_validation_depth {
    True -> Error("schema nesting limit exceeded")
    False ->
      case schema {
        cbor.Array(item_schemas) -> validate_definitions(item_schemas, depth)
        cbor.Map([#(cbor.Text("const"), _literal)]) -> Ok(Nil)
        cbor.Map([#(cbor.Text("array"), item_schema)]) ->
          validate_definition_at(item_schema, depth + 1)
        cbor.Map([#(cbor.Text("choice"), cbor.Array(options))]) ->
          case options {
            [] -> Error("choice must contain at least one option")
            _ -> validate_definitions(options, depth)
          }
        cbor.Map(fields) ->
          list.try_each(fields, fn(field) {
            case field.0 {
              cbor.Text(_) -> validate_definition_at(field.1, depth + 1)
              _ -> Error("record field names must be text")
            }
          })
        _literal -> Ok(Nil)
      }
  }
}

fn validate_definitions(
  schemas: List(cbor.Value),
  depth: Int,
) -> Result(Nil, String) {
  list.try_each(schemas, fn(schema) {
    validate_definition_at(schema, depth + 1)
  })
}

fn validate_value(
  schema: cbor.Value,
  argument: cbor.Value,
  path: String,
  depth: Int,
) -> Result(Nil, SchemaError) {
  case depth >= max_validation_depth {
    True -> Error(InvalidSchema("schema nesting limit exceeded"))
    False -> validate_at_depth(schema, argument, path, depth)
  }
}

fn validate_at_depth(
  schema: cbor.Value,
  argument: cbor.Value,
  path: String,
  depth: Int,
) -> Result(Nil, SchemaError) {
  case schema {
    cbor.Text("any") -> Ok(Nil)
    cbor.Text("uint") -> require(path, "uint", is_uint(argument))
    cbor.Text("int") -> require(path, "int", is_int(argument))
    cbor.Text("number") -> require(path, "number", is_number(argument))
    cbor.Text("text") -> require(path, "text", is_text(argument))
    cbor.Text("bytes") -> require(path, "bytes", is_bytes(argument))
    cbor.Text("bool") -> require(path, "bool", is_bool(argument))
    cbor.Text("float") -> require(path, "float", is_float(argument))
    cbor.Text("null") -> require(path, "null", argument == cbor.Null)
    cbor.Array(item_schemas) ->
      validate_tuple(item_schemas, argument, path, depth)
    cbor.Map([#(cbor.Text("const"), literal)]) ->
      require(path, "literal", argument == literal)
    cbor.Map([#(cbor.Text("array"), item_schema)]) ->
      validate_array(item_schema, argument, path, depth)
    cbor.Map([#(cbor.Text("choice"), cbor.Array(options))]) ->
      validate_choice(options, argument, path, depth)
    cbor.Map(fields) -> validate_record(fields, argument, path, depth)
    literal -> require(path, "literal", argument == literal)
  }
}

fn validate_tuple(
  schemas: List(cbor.Value),
  argument: cbor.Value,
  path: String,
  depth: Int,
) -> Result(Nil, SchemaError) {
  case argument {
    cbor.Array(items) ->
      case list.length(items) == list.length(schemas) {
        False -> Error(ArgumentMismatch(path:, expected: "tuple"))
        True ->
          list.try_fold(list.zip(schemas, items), 0, fn(index, pair) {
            use _ <- result.try(validate_value(
              pair.0,
              pair.1,
              path <> "[" <> int.to_string(index) <> "]",
              depth + 1,
            ))
            Ok(index + 1)
          })
          |> result.replace(Nil)
      }
    _ -> Error(ArgumentMismatch(path:, expected: "tuple"))
  }
}

fn validate_array(
  item_schema: cbor.Value,
  argument: cbor.Value,
  path: String,
  depth: Int,
) -> Result(Nil, SchemaError) {
  case argument {
    cbor.Array(items) ->
      list.try_fold(
        list.index_map(items, fn(item, index) { #(item, index) }),
        Nil,
        fn(_, pair) {
          validate_value(
            item_schema,
            pair.0,
            path <> "[" <> int.to_string(pair.1) <> "]",
            depth + 1,
          )
        },
      )
    _ -> Error(ArgumentMismatch(path:, expected: "array"))
  }
}

fn validate_choice(
  options: List(cbor.Value),
  argument: cbor.Value,
  path: String,
  depth: Int,
) -> Result(Nil, SchemaError) {
  case options {
    [] -> Error(InvalidSchema("choice must contain at least one option"))
    _ -> try_validate_choice(options, argument, path, depth)
  }
}

fn try_validate_choice(
  options: List(cbor.Value),
  argument: cbor.Value,
  path: String,
  depth: Int,
) -> Result(Nil, SchemaError) {
  case options {
    [] -> Error(ArgumentMismatch(path:, expected: "choice"))
    [option, ..rest] ->
      case validate_value(option, argument, path, depth + 1) {
        Ok(Nil) -> Ok(Nil)
        Error(ArgumentMismatch(..)) ->
          try_validate_choice(rest, argument, path, depth)
        Error(error) -> Error(error)
      }
  }
}

fn validate_record(
  fields: List(#(cbor.Value, cbor.Value)),
  argument: cbor.Value,
  path: String,
  depth: Int,
) -> Result(Nil, SchemaError) {
  case argument {
    cbor.Map(entries) ->
      case list.length(fields) == list.length(entries) {
        False -> Error(ArgumentMismatch(path:, expected: "closed map"))
        True ->
          list.try_fold(fields, Nil, fn(_, field) {
            case field.0 {
              cbor.Text(name) -> {
                use actual <- result.try(
                  find_text_field(entries, name)
                  |> result.replace_error(ArgumentMismatch(
                    path: path <> "." <> name,
                    expected: "required field",
                  )),
                )
                validate_value(field.1, actual, path <> "." <> name, depth + 1)
              }
              _ -> Error(InvalidSchema("record field names must be text"))
            }
          })
      }
    _ -> Error(ArgumentMismatch(path:, expected: "map"))
  }
}

fn find_text_field(
  entries: List(#(cbor.Value, cbor.Value)),
  name: String,
) -> Result(cbor.Value, Nil) {
  use pair <- result.try(
    list.find(entries, fn(entry) { entry.0 == cbor.Text(name) }),
  )
  Ok(pair.1)
}

fn require(
  path: String,
  expected: String,
  matches: Bool,
) -> Result(Nil, SchemaError) {
  case matches {
    True -> Ok(Nil)
    False -> Error(ArgumentMismatch(path:, expected:))
  }
}

fn is_uint(value: cbor.Value) -> Bool {
  case value {
    cbor.Uint(_) -> True
    _ -> False
  }
}

fn is_int(value: cbor.Value) -> Bool {
  case value {
    cbor.Uint(_) | cbor.Nint(_) -> True
    _ -> False
  }
}

fn is_number(value: cbor.Value) -> Bool {
  is_int(value) || is_float(value)
}

fn is_text(value: cbor.Value) -> Bool {
  case value {
    cbor.Text(_) -> True
    _ -> False
  }
}

fn is_bytes(value: cbor.Value) -> Bool {
  case value {
    cbor.Bytes(_) -> True
    _ -> False
  }
}

fn is_bool(value: cbor.Value) -> Bool {
  case value {
    cbor.Bool(_) -> True
    _ -> False
  }
}

fn is_float(value: cbor.Value) -> Bool {
  case value {
    cbor.Float(_) -> True
    _ -> False
  }
}
