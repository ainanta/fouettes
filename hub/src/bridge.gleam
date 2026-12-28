//// The only external JSON entry point: parse, schema-type, then encode CBOR.
//// 唯一的外部 JSON 入口：解析、按 schema 定型，然后编码 CBOR。

import bridge/json
import bridge/schema
import cbor_gleam as cbor
import gleam/result
import verb/schema as schema_validator

/// Summary: failures at the JSON syntax or schema-typing boundary.
/// JSON 语法边界或 schema 定型边界的失败。
pub type BridgeError {
  /// The request body is not one accepted JSON value. 请求体不是一个可接受的 JSON 值。
  InvalidJson(error: json.ParseError)
  /// The compiled schema or schema-directed value is invalid. schema 编译物或定型值非法。
  InvalidArguments(error: schema.SchemaError)
}

/// Summary: converts one complete JSON body directly into deterministic CBOR.
/// 将一个完整 JSON 请求体直接转换为确定性 CBOR。
/// Params: schema_bytes is the registered closed M0 schema; body is never JSON-normalized.
/// schema_bytes 为注册的封闭 M0 schema；body 不经过 JSON 规范化。
/// Returns: canonical bytes suitable for Intent, journal, and SHA-256 audit hashing.
/// 返回适用于 Intent、journal 与 SHA-256 审计哈希的规范字节。
/// Errors: duplicate keys, undefined fields, schema mismatches and malformed schemas are rejected.
/// 重复键、未定义字段、schema 不匹配与非法 schema 均被拒绝。
/// Invariants: no JCS or intermediate canonical JSON exists; key order and whitespace
/// cannot affect output, and integral float spellings become CBOR integers for int schemas.
/// 不存在 JCS 或中间规范 JSON；键序与空白不影响输出，整数 schema 下的小数写法归一为 CBOR 整数。
/// Side effects: none. 无副作用。
pub fn encode(
  body body: BitArray,
  schema_bytes schema_bytes: BitArray,
) -> Result(BitArray, BridgeError) {
  use input <- result.try(json.parse(body) |> result.map_error(InvalidJson))
  use compiled <- result.try(
    cbor.decode(schema_bytes)
    |> result.map_error(fn(error) {
      InvalidArguments(schema.SchemaMalformed(error))
    }),
  )
  use _ <- result.try(
    schema_validator.validate_definition(compiled)
    |> result.map_error(fn(reason) {
      InvalidArguments(schema.InvalidSchema(reason))
    }),
  )
  use typed <- result.try(
    schema.type_value(schema: compiled, input:)
    |> result.map_error(InvalidArguments),
  )
  Ok(cbor.encode(typed))
}
