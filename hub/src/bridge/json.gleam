//// Strict JSON parsing that preserves object pairs and number tokens for schema typing.
//// 严格 JSON 解析，为 schema 定型保留对象键值对与数值原始标记。

import gleam/bit_array
import gleam/list
import gleam/result
import gleam/string

const max_depth = 64

/// Summary: JSON data with source number spelling retained until schema typing.
/// JSON 数据；数值原始写法保留到 schema 定型阶段。
/// Invariants: object keys are decoded strings and are unique within each object.
/// 对象键为解码后的字符串，且每个对象内部互不重复。
pub type Value {
  Object(List(#(String, Value)))
  Array(List(Value))
  String(String)
  Number(String)
  Bool(Bool)
  Null
}

/// Summary: total rejection categories for untrusted JSON input.
/// 不可信 JSON 输入的完整拒绝类别。
pub type ParseError {
  /// Input is not valid UTF-8. 输入不是合法 UTF-8。
  InvalidUtf8
  /// JSON grammar, escapes, or trailing input is invalid. JSON 语法、转义或尾部输入非法。
  InvalidSyntax
  /// One object contains the same decoded key more than once. 同一对象含有重复的解码后键。
  DuplicateKey
  /// Nesting exceeds the bounded parser depth. 嵌套超过解析器深度上限。
  DepthLimitExceeded
}

/// Summary: parses exactly one UTF-8 JSON value without discarding duplicate keys.
/// 解析恰好一个 UTF-8 JSON 值，不丢弃重复键。
/// Params: input is the complete request body, not a prefix. input 为完整请求体而非前缀。
/// Returns: a pair-preserving tree whose number tokens remain unrounded.
/// 返回保留键值对的树；数值标记未经舍入。
/// Errors: invalid syntax, duplicate decoded keys, invalid UTF-8, and excess depth are rejected.
/// 非法语法、重复解码键、非法 UTF-8 与过深嵌套均被拒绝。
/// Side effects: none. 无副作用。
pub fn parse(input: BitArray) -> Result(Value, ParseError) {
  use _ <- result.try(
    bit_array.to_string(input) |> result.replace_error(InvalidUtf8),
  )
  let input = skip_whitespace(input)
  use #(value, rest) <- result.try(parse_value(input, 0))
  case skip_whitespace(rest) {
    <<>> -> Ok(value)
    _ -> Error(InvalidSyntax)
  }
}

fn parse_value(
  input: BitArray,
  depth: Int,
) -> Result(#(Value, BitArray), ParseError) {
  case depth >= max_depth {
    True -> Error(DepthLimitExceeded)
    False ->
      case input {
        <<123, rest:bits>> -> parse_object(skip_whitespace(rest), depth, [])
        <<91, rest:bits>> -> parse_array(skip_whitespace(rest), depth, [])
        <<34, rest:bits>> -> {
          use #(value, rest) <- result.try(parse_string(rest, <<>>))
          Ok(#(String(value), rest))
        }
        <<116, 114, 117, 101, rest:bits>> -> Ok(#(Bool(True), rest))
        <<102, 97, 108, 115, 101, rest:bits>> -> Ok(#(Bool(False), rest))
        <<110, 117, 108, 108, rest:bits>> -> Ok(#(Null, rest))
        <<first, _:bits>> if first == 45 || { first >= 48 && first <= 57 } ->
          parse_number(input)
        _ -> Error(InvalidSyntax)
      }
  }
}

fn parse_object(
  input: BitArray,
  depth: Int,
  entries: List(#(String, Value)),
) -> Result(#(Value, BitArray), ParseError) {
  case input {
    <<125, rest:bits>> -> Ok(#(Object(list.reverse(entries)), rest))
    <<34, rest:bits>> -> {
      use #(key, rest) <- result.try(parse_string(rest, <<>>))
      case list.any(entries, fn(entry) { entry.0 == key }) {
        True -> Error(DuplicateKey)
        False -> {
          let rest = skip_whitespace(rest)
          case rest {
            <<58, rest:bits>> -> {
              let rest = skip_whitespace(rest)
              use #(value, rest) <- result.try(parse_value(rest, depth + 1))
              let rest = skip_whitespace(rest)
              case rest {
                <<44, rest:bits>> ->
                  parse_object_next(skip_whitespace(rest), depth, [
                    #(key, value),
                    ..entries
                  ])
                <<125, rest:bits>> ->
                  Ok(#(Object(list.reverse([#(key, value), ..entries])), rest))
                _ -> Error(InvalidSyntax)
              }
            }
            _ -> Error(InvalidSyntax)
          }
        }
      }
    }
    _ -> Error(InvalidSyntax)
  }
}

fn parse_object_next(
  input: BitArray,
  depth: Int,
  entries: List(#(String, Value)),
) -> Result(#(Value, BitArray), ParseError) {
  case input {
    <<34, _:bits>> -> parse_object(input, depth, entries)
    _ -> Error(InvalidSyntax)
  }
}

fn parse_array(
  input: BitArray,
  depth: Int,
  items: List(Value),
) -> Result(#(Value, BitArray), ParseError) {
  case input {
    <<93, rest:bits>> -> Ok(#(Array(list.reverse(items)), rest))
    _ -> {
      use #(item, rest) <- result.try(parse_value(input, depth + 1))
      let rest = skip_whitespace(rest)
      case rest {
        <<44, rest:bits>> -> {
          let rest = skip_whitespace(rest)
          case rest {
            <<93, _:bits>> -> Error(InvalidSyntax)
            _ -> parse_array(rest, depth, [item, ..items])
          }
        }
        <<93, rest:bits>> -> Ok(#(Array(list.reverse([item, ..items])), rest))
        _ -> Error(InvalidSyntax)
      }
    }
  }
}

fn parse_string(
  input: BitArray,
  encoded: BitArray,
) -> Result(#(String, BitArray), ParseError) {
  case input {
    <<34, rest:bits>> -> {
      use value <- result.try(
        bit_array.to_string(encoded) |> result.replace_error(InvalidSyntax),
      )
      Ok(#(value, rest))
    }
    <<92, 34, rest:bits>> -> parse_string(rest, <<encoded:bits, 34>>)
    <<92, 92, rest:bits>> -> parse_string(rest, <<encoded:bits, 92>>)
    <<92, 47, rest:bits>> -> parse_string(rest, <<encoded:bits, 47>>)
    <<92, 98, rest:bits>> -> parse_string(rest, <<encoded:bits, 8>>)
    <<92, 102, rest:bits>> -> parse_string(rest, <<encoded:bits, 12>>)
    <<92, 110, rest:bits>> -> parse_string(rest, <<encoded:bits, 10>>)
    <<92, 114, rest:bits>> -> parse_string(rest, <<encoded:bits, 13>>)
    <<92, 116, rest:bits>> -> parse_string(rest, <<encoded:bits, 9>>)
    <<92, 117, rest:bits>> -> parse_unicode_escape(rest, encoded)
    <<92, _:bits>> -> Error(InvalidSyntax)
    <<byte, _:bits>> if byte < 32 -> Error(InvalidSyntax)
    <<byte, rest:bits>> -> parse_string(rest, <<encoded:bits, byte>>)
    _ -> Error(InvalidSyntax)
  }
}

fn parse_unicode_escape(
  input: BitArray,
  encoded: BitArray,
) -> Result(#(String, BitArray), ParseError) {
  use #(codepoint, rest) <- result.try(parse_hex_quad(input))
  case codepoint >= 0xD800 && codepoint <= 0xDBFF {
    True ->
      case rest {
        <<92, 117, rest:bits>> -> {
          use #(low, rest) <- result.try(parse_hex_quad(rest))
          case low >= 0xDC00 && low <= 0xDFFF {
            True -> {
              let combined =
                0x10000 + { codepoint - 0xD800 } * 0x400 + low - 0xDC00
              use codepoint <- result.try(
                string.utf_codepoint(combined)
                |> result.replace_error(InvalidSyntax),
              )
              let encoded_codepoint =
                bit_array.from_string(string.from_utf_codepoints([codepoint]))
              parse_string(rest, <<encoded:bits, encoded_codepoint:bits>>)
            }
            False -> Error(InvalidSyntax)
          }
        }
        _ -> Error(InvalidSyntax)
      }
    False ->
      case codepoint >= 0xDC00 && codepoint <= 0xDFFF {
        True -> Error(InvalidSyntax)
        False -> {
          use codepoint <- result.try(
            string.utf_codepoint(codepoint)
            |> result.replace_error(InvalidSyntax),
          )
          let encoded_codepoint =
            bit_array.from_string(string.from_utf_codepoints([codepoint]))
          parse_string(rest, <<encoded:bits, encoded_codepoint:bits>>)
        }
      }
  }
}

fn parse_hex_quad(input: BitArray) -> Result(#(Int, BitArray), ParseError) {
  case input {
    <<a, b, c, d, rest:bits>> -> {
      use a <- result.try(hex_value(a))
      use b <- result.try(hex_value(b))
      use c <- result.try(hex_value(c))
      use d <- result.try(hex_value(d))
      Ok(#(a * 4096 + b * 256 + c * 16 + d, rest))
    }
    _ -> Error(InvalidSyntax)
  }
}

fn hex_value(byte: Int) -> Result(Int, ParseError) {
  case byte {
    _ if byte >= 48 && byte <= 57 -> Ok(byte - 48)
    _ if byte >= 65 && byte <= 70 -> Ok(byte - 55)
    _ if byte >= 97 && byte <= 102 -> Ok(byte - 87)
    _ -> Error(InvalidSyntax)
  }
}

fn parse_number(input: BitArray) -> Result(#(Value, BitArray), ParseError) {
  use #(unsigned, negative) <- result.try(case input {
    <<45, rest:bits>> -> Ok(#(rest, True))
    _ -> Ok(#(input, False))
  })
  use rest <- result.try(parse_integer_part(unsigned))
  use rest <- result.try(parse_fraction(rest))
  let rest = parse_exponent(rest)
  let consumed = bit_array.byte_size(input) - bit_array.byte_size(rest)
  case input {
    <<token:size(consumed)-bytes, _:bits>> -> {
      use token <- result.try(
        bit_array.to_string(token) |> result.replace_error(InvalidSyntax),
      )
      case negative && token == "-" {
        True -> Error(InvalidSyntax)
        False -> Ok(#(Number(token), rest))
      }
    }
    _ -> Error(InvalidSyntax)
  }
}

fn parse_integer_part(input: BitArray) -> Result(BitArray, ParseError) {
  case input {
    <<48, rest:bits>> -> Ok(rest)
    <<first, _:bits>> if first >= 49 && first <= 57 -> Ok(skip_digits(input))
    _ -> Error(InvalidSyntax)
  }
}

fn parse_fraction(input: BitArray) -> Result(BitArray, ParseError) {
  case input {
    <<46, rest:bits>> ->
      case rest {
        <<first, _:bits>> if first >= 48 && first <= 57 -> Ok(skip_digits(rest))
        _ -> Error(InvalidSyntax)
      }
    _ -> Ok(input)
  }
}

fn parse_exponent(input: BitArray) -> BitArray {
  case input {
    <<marker, rest:bits>> if marker == 101 || marker == 69 -> {
      let rest = case rest {
        <<sign, rest:bits>> if sign == 43 || sign == 45 -> rest
        _ -> rest
      }
      case rest {
        <<first, _:bits>> if first >= 48 && first <= 57 -> skip_digits(rest)
        _ -> input
      }
    }
    _ -> input
  }
}

fn skip_digits(input: BitArray) -> BitArray {
  case input {
    <<digit, rest:bits>> if digit >= 48 && digit <= 57 -> skip_digits(rest)
    _ -> input
  }
}

fn skip_whitespace(input: BitArray) -> BitArray {
  case input {
    <<byte, rest:bits>> if byte == 32 || byte == 9 || byte == 10 || byte == 13 ->
      skip_whitespace(rest)
    _ -> input
  }
}

/// Summary: reports whether a number token uses JSON fraction or exponent syntax.
/// 报告数值标记是否使用 JSON 小数或指数语法。
pub fn is_float_token(token: String) -> Bool {
  string.contains(token, ".")
  || string.contains(token, "e")
  || string.contains(token, "E")
}
