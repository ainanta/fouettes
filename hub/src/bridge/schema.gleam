//// Schema-directed JSON to CBOR value typing for the closed M0 schema subset.
//// 面向封闭 M0 schema 子集的 JSON 到 CBOR 值定型。

import bridge/json
import cbor_gleam as cbor
import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string

const max_depth = 64

const max_u64 = 0xFFFF_FFFF_FFFF_FFFF

const min_cbor_int = -0x1_0000_0000_0000_0000

/// Summary: schema decoding, schema structure, or JSON typing failures.
/// schema 解码、schema 结构或 JSON 定型失败类别。
pub type SchemaError {
  /// The compiled schema is not deterministic CBOR. schema 编译物不是确定性 CBOR。
  SchemaMalformed(error: cbor.CborError)
  /// The schema is outside the closed M0 subset. schema 超出封闭 M0 子集。
  InvalidSchema(reason: String)
  /// JSON does not match the schema at this value path. JSON 在给定值路径上不符合 schema。
  ArgumentMismatch(path: String, expected: String)
}

/// Summary: converts one parsed JSON value according to a compiled schema.
/// 按 schema 编译物转换一个已解析 JSON 值。
/// Params: schema must use the closed M0 subset; input retains source number tokens.
/// schema 必须使用封闭 M0 子集；输入保留数值原始标记。
/// Returns: a fully typed value suitable for the deterministic CBOR encoder.
/// 返回可直接交给确定性 CBOR 编码器的完整定型值。
/// Errors: unknown fields, missing fields, type mismatches, non-integral integers,
/// out-of-range integers, non-finite floats and malformed schemas are rejected.
/// 未知字段、缺字段、类型不符、非整数值、整数越界、非有限浮点与非法 schema 均被拒绝。
/// Side effects: none. 无副作用。
pub fn type_value(
  schema schema: cbor.Value,
  input input: json.Value,
) -> Result(cbor.Value, SchemaError) {
  type_at(schema, input, "$", 0)
}

fn type_at(
  schema: cbor.Value,
  input: json.Value,
  path: String,
  depth: Int,
) -> Result(cbor.Value, SchemaError) {
  case depth >= max_depth {
    True -> Error(InvalidSchema("schema nesting limit exceeded"))
    False ->
      case schema {
        cbor.Text("any") -> type_any(input, path, depth)
        cbor.Text("uint") -> type_uint(input, path)
        cbor.Text("int") -> type_int(input, path)
        cbor.Text("number") -> type_number(input, path)
        cbor.Text("text") -> type_text(input, path)
        cbor.Text("bytes") -> type_bytes(input, path)
        cbor.Text("bool") -> type_bool(input, path)
        cbor.Text("float") -> type_float(input, path)
        cbor.Text("null") -> type_null(input, path)
        cbor.Array(schemas) -> type_tuple(schemas, input, path, depth)
        cbor.Map([#(cbor.Text("const"), literal)]) ->
          type_literal(literal, input, path, depth)
        cbor.Map([#(cbor.Text("array"), item_schema)]) ->
          type_array(item_schema, input, path, depth)
        cbor.Map([#(cbor.Text("choice"), cbor.Array(options))]) ->
          type_choice(options, input, path, depth)
        cbor.Map(fields) -> type_record(fields, input, path, depth)
        literal -> type_literal(literal, input, path, depth)
      }
  }
}

fn type_any(
  input: json.Value,
  path: String,
  depth: Int,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Null -> Ok(cbor.Null)
    json.Bool(value) -> Ok(cbor.Bool(value))
    json.String(value) -> Ok(cbor.Text(value))
    json.Number(token) -> number_from_token(token, path, "number")
    json.Array(items) -> {
      use typed <- result.try(
        list.try_map(
          list.index_map(items, fn(item, index) { #(item, index) }),
          fn(pair) {
            type_any(
              pair.0,
              path <> "[" <> int.to_string(pair.1) <> "]",
              depth + 1,
            )
          },
        ),
      )
      Ok(cbor.Array(typed))
    }
    json.Object(entries) -> {
      use typed <- result.try(
        list.try_map(entries, fn(entry) {
          use value <- result.try(type_any(
            entry.1,
            path <> "." <> entry.0,
            depth + 1,
          ))
          Ok(#(cbor.Text(entry.0), value))
        }),
      )
      Ok(cbor.Map(typed))
    }
  }
}

fn type_uint(
  input: json.Value,
  path: String,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Number(token) -> {
      use value <- result.try(
        exact_integer(token)
        |> result.replace_error(ArgumentMismatch(path:, expected: "uint")),
      )
      case value >= 0 && value <= max_u64 {
        True -> Ok(cbor.Uint(value))
        False -> Error(ArgumentMismatch(path:, expected: "uint"))
      }
    }
    _ -> Error(ArgumentMismatch(path:, expected: "uint"))
  }
}

fn type_int(
  input: json.Value,
  path: String,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Number(token) ->
      exact_integer(token)
      |> result.replace_error(ArgumentMismatch(path:, expected: "int"))
      |> result.try(integer_value(_, path, "int"))
    _ -> Error(ArgumentMismatch(path:, expected: "int"))
  }
}

fn type_number(
  input: json.Value,
  path: String,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Number(token) -> number_from_token(token, path, "number")
    _ -> Error(ArgumentMismatch(path:, expected: "number"))
  }
}

fn type_float(
  input: json.Value,
  path: String,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Number(token) -> float_from_token(token, path, "float")
    _ -> Error(ArgumentMismatch(path:, expected: "float"))
  }
}

fn type_text(
  input: json.Value,
  path: String,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.String(value) -> Ok(cbor.Text(value))
    _ -> Error(ArgumentMismatch(path:, expected: "text"))
  }
}

fn type_bool(
  input: json.Value,
  path: String,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Bool(value) -> Ok(cbor.Bool(value))
    _ -> Error(ArgumentMismatch(path:, expected: "bool"))
  }
}

fn type_null(
  input: json.Value,
  path: String,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Null -> Ok(cbor.Null)
    _ -> Error(ArgumentMismatch(path:, expected: "null"))
  }
}

fn type_bytes(
  input: json.Value,
  path: String,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Object([#("$bytes", json.String(hex))]) ->
      decode_hex(hex)
      |> result.map(cbor.Bytes)
      |> result.replace_error(ArgumentMismatch(path:, expected: "bytes"))
    _ -> Error(ArgumentMismatch(path:, expected: "bytes"))
  }
}

fn type_tuple(
  schemas: List(cbor.Value),
  input: json.Value,
  path: String,
  depth: Int,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Array(items) ->
      case list.length(items) == list.length(schemas) {
        True -> {
          use typed <- result.try(
            list.try_map(
              list.zip(
                schemas,
                list.index_map(items, fn(item, index) { #(item, index) }),
              ),
              fn(pair) {
                let #(item, index) = pair.1
                type_at(
                  pair.0,
                  item,
                  path <> "[" <> int.to_string(index) <> "]",
                  depth + 1,
                )
              },
            ),
          )
          Ok(cbor.Array(typed))
        }
        False -> Error(ArgumentMismatch(path:, expected: "tuple"))
      }
    _ -> Error(ArgumentMismatch(path:, expected: "tuple"))
  }
}

fn type_array(
  schema: cbor.Value,
  input: json.Value,
  path: String,
  depth: Int,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Array(items) -> {
      use typed <- result.try(
        list.try_map(
          list.index_map(items, fn(item, index) { #(item, index) }),
          fn(pair) {
            type_at(
              schema,
              pair.0,
              path <> "[" <> int.to_string(pair.1) <> "]",
              depth + 1,
            )
          },
        ),
      )
      Ok(cbor.Array(typed))
    }
    _ -> Error(ArgumentMismatch(path:, expected: "array"))
  }
}

fn type_choice(
  options: List(cbor.Value),
  input: json.Value,
  path: String,
  depth: Int,
) -> Result(cbor.Value, SchemaError) {
  case options {
    [] -> Error(InvalidSchema("choice must contain at least one option"))
    _ -> try_choice(options, input, path, depth)
  }
}

fn try_choice(
  options: List(cbor.Value),
  input: json.Value,
  path: String,
  depth: Int,
) -> Result(cbor.Value, SchemaError) {
  case options {
    [] -> Error(ArgumentMismatch(path:, expected: "choice"))
    [option, ..rest] ->
      case type_at(option, input, path, depth + 1) {
        Ok(value) -> Ok(value)
        Error(ArgumentMismatch(..)) -> try_choice(rest, input, path, depth)
        Error(error) -> Error(error)
      }
  }
}

fn type_record(
  fields: List(#(cbor.Value, cbor.Value)),
  input: json.Value,
  path: String,
  depth: Int,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Object(entries) -> {
      use _ <- result.try(require_defined_fields(fields, entries, path))
      use typed <- result.try(
        list.try_map(fields, fn(field) {
          case field.0 {
            cbor.Text(name) -> {
              use actual <- result.try(
                find_field(entries, name)
                |> result.replace_error(ArgumentMismatch(
                  path: path <> "." <> name,
                  expected: "required field",
                )),
              )
              use value <- result.try(type_at(
                field.1,
                actual,
                path <> "." <> name,
                depth + 1,
              ))
              Ok(#(cbor.Text(name), value))
            }
            _ -> Error(InvalidSchema("record field names must be text"))
          }
        }),
      )
      Ok(cbor.Map(typed))
    }
    _ -> Error(ArgumentMismatch(path:, expected: "map"))
  }
}

fn require_defined_fields(
  fields: List(#(cbor.Value, cbor.Value)),
  entries: List(#(String, json.Value)),
  path: String,
) -> Result(Nil, SchemaError) {
  list.try_each(entries, fn(entry) {
    case list.any(fields, fn(field) { field.0 == cbor.Text(entry.0) }) {
      True -> Ok(Nil)
      False ->
        Error(ArgumentMismatch(
          path: path <> "." <> entry.0,
          expected: "defined field",
        ))
    }
  })
}

fn find_field(
  entries: List(#(String, json.Value)),
  name: String,
) -> Result(json.Value, Nil) {
  use pair <- result.try(list.find(entries, fn(entry) { entry.0 == name }))
  Ok(pair.1)
}

fn type_literal(
  literal: cbor.Value,
  input: json.Value,
  path: String,
  depth: Int,
) -> Result(cbor.Value, SchemaError) {
  case literal {
    cbor.Uint(_) | cbor.Nint(_) ->
      case input {
        json.Number(token) -> {
          use value <- result.try(
            exact_integer(token)
            |> result.replace_error(ArgumentMismatch(path:, expected: "literal")),
          )
          use typed <- result.try(integer_value(value, path, "literal"))
          require_literal(literal, typed, path)
        }
        _ -> Error(ArgumentMismatch(path:, expected: "literal"))
      }
    cbor.Float(_) ->
      case input {
        json.Number(token) -> {
          use typed <- result.try(float_from_token(token, path, "literal"))
          require_literal(literal, typed, path)
        }
        _ -> Error(ArgumentMismatch(path:, expected: "literal"))
      }
    cbor.Text(expected) ->
      case input {
        json.String(actual) if actual == expected -> Ok(literal)
        _ -> Error(ArgumentMismatch(path:, expected: "literal"))
      }
    cbor.Bytes(_) -> {
      use typed <- result.try(type_bytes(input, path))
      require_literal(literal, typed, path)
    }
    cbor.Bool(expected) ->
      case input {
        json.Bool(actual) if actual == expected -> Ok(literal)
        _ -> Error(ArgumentMismatch(path:, expected: "literal"))
      }
    cbor.Null ->
      case input {
        json.Null -> Ok(literal)
        _ -> Error(ArgumentMismatch(path:, expected: "literal"))
      }
    cbor.Array(expected) -> type_literal_array(expected, input, path, depth)
    cbor.Map(expected) -> type_literal_map(expected, input, path, depth)
    cbor.Tag(_, _) | cbor.Undefined | cbor.Simple(_) ->
      Error(ArgumentMismatch(path:, expected: "JSON-representable literal"))
  }
}

fn type_literal_array(
  expected: List(cbor.Value),
  input: json.Value,
  path: String,
  depth: Int,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Array(items) ->
      case list.length(items) == list.length(expected) {
        True -> {
          use typed <- result.try(
            list.try_map(
              list.zip(
                expected,
                list.index_map(items, fn(item, index) { #(item, index) }),
              ),
              fn(pair) {
                let #(item, index) = pair.1
                type_literal(
                  pair.0,
                  item,
                  path <> "[" <> int.to_string(index) <> "]",
                  depth + 1,
                )
              },
            ),
          )
          Ok(cbor.Array(typed))
        }
        False -> Error(ArgumentMismatch(path:, expected: "literal"))
      }
    _ -> Error(ArgumentMismatch(path:, expected: "literal"))
  }
}

fn type_literal_map(
  expected: List(#(cbor.Value, cbor.Value)),
  input: json.Value,
  path: String,
  depth: Int,
) -> Result(cbor.Value, SchemaError) {
  case input {
    json.Object(entries) ->
      case list.length(entries) == list.length(expected) {
        True -> {
          use typed <- result.try(
            list.try_map(expected, fn(field) {
              case field.0 {
                cbor.Text(name) -> {
                  use actual <- result.try(
                    find_field(entries, name)
                    |> result.replace_error(ArgumentMismatch(
                      path:,
                      expected: "literal",
                    )),
                  )
                  use value <- result.try(type_literal(
                    field.1,
                    actual,
                    path <> "." <> name,
                    depth + 1,
                  ))
                  Ok(#(cbor.Text(name), value))
                }
                _ ->
                  Error(ArgumentMismatch(
                    path:,
                    expected: "JSON-representable literal",
                  ))
              }
            }),
          )
          Ok(cbor.Map(typed))
        }
        False -> Error(ArgumentMismatch(path:, expected: "literal"))
      }
    _ -> Error(ArgumentMismatch(path:, expected: "literal"))
  }
}

fn require_literal(
  expected: cbor.Value,
  actual: cbor.Value,
  path: String,
) -> Result(cbor.Value, SchemaError) {
  case expected == actual {
    True -> Ok(actual)
    False -> Error(ArgumentMismatch(path:, expected: "literal"))
  }
}

fn number_from_token(
  token: String,
  path: String,
  expected: String,
) -> Result(cbor.Value, SchemaError) {
  case json.is_float_token(token) {
    True -> float_from_token(token, path, expected)
    False ->
      exact_integer(token)
      |> result.replace_error(ArgumentMismatch(path:, expected:))
      |> result.try(integer_value(_, path, expected))
  }
}

fn integer_value(
  value: Int,
  path: String,
  expected: String,
) -> Result(cbor.Value, SchemaError) {
  case value >= 0 && value <= max_u64 {
    True -> Ok(cbor.Uint(value))
    False ->
      case value < 0 && value >= min_cbor_int {
        True -> Ok(cbor.Nint(-1 - value))
        False -> Error(ArgumentMismatch(path:, expected:))
      }
  }
}

fn float_from_token(
  token: String,
  path: String,
  expected: String,
) -> Result(cbor.Value, SchemaError) {
  let parseable = case string.contains(token, ".") {
    True -> token
    False ->
      case string.contains(token, "e") || string.contains(token, "E") {
        True ->
          case string.split(token, "e"), string.split(token, "E") {
            [mantissa, exponent], _ -> mantissa <> ".0e" <> exponent
            _, [mantissa, exponent] -> mantissa <> ".0E" <> exponent
            _, _ -> token
          }
        False -> token <> ".0"
      }
  }
  case float.parse(parseable) {
    Ok(value) -> {
      let assert <<bits:64>> = <<value:float>>
      case int.bitwise_and(int.bitwise_shift_right(bits, 52), 0x7FF) {
        0x7FF -> Error(ArgumentMismatch(path:, expected:))
        _ -> Ok(cbor.Float(value))
      }
    }
    Error(Nil) -> Error(ArgumentMismatch(path:, expected:))
  }
}

type NumberParts {
  NumberParts(negative: Bool, whole: String, fraction: String, exponent: Int)
}

fn exact_integer(token: String) -> Result(Int, Nil) {
  use parts <- result.try(number_parts(token))
  let digits = drop_leading_zeroes(parts.whole <> parts.fraction)
  case digits == "" {
    True -> Ok(0)
    False -> {
      let power = parts.exponent - string.length(parts.fraction)
      use digits <- result.try(case power >= 0 {
        True -> {
          case string.length(digits) + power <= 20 {
            True -> Ok(digits <> string.repeat("0", power))
            False -> Error(Nil)
          }
        }
        False -> {
          let removed = -power
          let kept = string.length(digits) - removed
          case kept > 0 && kept <= 20 {
            True -> {
              let trailing = string.drop_start(digits, kept)
              case all_zeroes(trailing) {
                True -> Ok(string.slice(digits, 0, kept))
                False -> Error(Nil)
              }
            }
            False -> Error(Nil)
          }
        }
      })
      use value <- result.try(
        int.parse(case parts.negative {
          True -> "-" <> digits
          False -> digits
        }),
      )
      Ok(value)
    }
  }
}

fn number_parts(token: String) -> Result(NumberParts, Nil) {
  let #(mantissa, exponent) = case
    string.split(token, "e"),
    string.split(token, "E")
  {
    [mantissa, exponent], _ -> #(mantissa, exponent)
    _, [mantissa, exponent] -> #(mantissa, exponent)
    _, _ -> #(token, "0")
  }
  use exponent <- result.try(int.parse(exponent))
  let #(negative, unsigned) = case string.starts_with(mantissa, "-") {
    True -> #(True, string.drop_start(mantissa, 1))
    False -> #(False, mantissa)
  }
  case string.split(unsigned, ".") {
    [whole, fraction] ->
      Ok(NumberParts(negative:, whole:, fraction:, exponent:))
    [whole] -> Ok(NumberParts(negative:, whole:, fraction: "", exponent:))
    _ -> Error(Nil)
  }
}

fn drop_leading_zeroes(value: String) -> String {
  case string.pop_grapheme(value) {
    Ok(#("0", rest)) -> drop_leading_zeroes(rest)
    _ -> value
  }
}

fn all_zeroes(value: String) -> Bool {
  case string.pop_grapheme(value) {
    Ok(#("0", rest)) -> all_zeroes(rest)
    Ok(_) -> False
    Error(Nil) -> True
  }
}

fn decode_hex(value: String) -> Result(BitArray, Nil) {
  case string.length(value) % 2 {
    0 ->
      value
      |> string.to_graphemes
      |> list.sized_chunk(2)
      |> list.try_map(fn(pair) {
        case pair {
          [first, second] -> int.base_parse(first <> second, 16)
          _ -> Error(Nil)
        }
      })
      |> result.map(fn(bytes) {
        list.fold(bytes, <<>>, fn(encoded, byte) { <<encoded:bits, byte>> })
      })
    _ -> Error(Nil)
  }
}
