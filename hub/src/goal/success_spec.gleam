//// Pure Manifest success-window and rollback declaration decoding.
//// 纯 Manifest 成功观察窗与回滚声明解码。

import cbor_gleam as cbor
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string

/// Summary: one validated probe reference and its positive observation window in milliseconds.
/// 一个已校验 probe 引用及其以毫秒表示的正观察窗。
pub type Criterion {
  Criterion(probe: String, duration_ms: Int)
}

/// Summary: orchestration-relevant fields from a durable canonical Manifest.
/// 持久规范 Manifest 中与编排相关的字段。
pub type SuccessSpec {
  SuccessSpec(criteria: List(Criterion), rollback_requested: Bool)
}

/// Summary: the durable Manifest does not satisfy its accepted success schema.
/// 持久 Manifest 不符合已接受的成功判定 schema。
pub type SpecError {
  InvalidSuccessSpec
}

/// Summary: decodes only validated success and rollback fields without performing IO.
/// 只解码已校验的 success 与 rollback 字段，不执行 IO。
/// Invariants: an absent success list is empty; rollback is requested only by an explicit section.
/// 不变量：缺失 success 列表按空列表处理；只有显式 rollback 段才请求回滚。
pub fn decode(bytes: BitArray) -> Result(SuccessSpec, SpecError) {
  use value <- result.try(
    cbor.decode(bytes) |> result.replace_error(InvalidSuccessSpec),
  )
  case value {
    cbor.Map(entries) -> {
      use criteria <- result.try(
        case list.key_find(entries, cbor.Text("success")) {
          Ok(cbor.Array(values)) -> list.try_map(values, decode_criterion)
          Ok(_) -> Error(InvalidSuccessSpec)
          Error(Nil) -> Ok([])
        },
      )
      let rollback_requested = case
        list.key_find(entries, cbor.Text("rollback"))
      {
        Ok(cbor.Map(_)) -> True
        _ -> False
      }
      Ok(SuccessSpec(criteria:, rollback_requested:))
    }
    _ -> Error(InvalidSuccessSpec)
  }
}

/// Summary: converts a criterion into the canonical service ctl path for its target.
/// 将 criterion 转换为目标服务的规范 ctl 路径。
/// Errors: rejects cross-service references, missing verb names and non-svc references.
/// 拒绝跨服务引用、缺失动词名及非 svc 引用。
pub fn probe_path(
  criterion: Criterion,
  target_service: String,
) -> Result(String, SpecError) {
  case string.starts_with(criterion.probe, "svc/") {
    False -> Error(InvalidSuccessSpec)
    True -> {
      let verb_name = string.drop_start(criterion.probe, 4)
      case string.split_once(verb_name, ".") {
        Ok(#(service, probe))
          if service == target_service && service != "" && probe != ""
        -> Ok("/svc/" <> service <> "/ctl/svc." <> probe)
        _ -> Error(InvalidSuccessSpec)
      }
    }
  }
}

fn decode_criterion(value: cbor.Value) -> Result(Criterion, SpecError) {
  case value {
    cbor.Map(entries) -> {
      use probe <- result.try(required_text(entries, "probe"))
      use duration_ms <- result.try(required_duration(entries))
      Ok(Criterion(probe:, duration_ms:))
    }
    _ -> Error(InvalidSuccessSpec)
  }
}

fn required_text(
  entries: List(#(cbor.Value, cbor.Value)),
  name: String,
) -> Result(String, SpecError) {
  case list.key_find(entries, cbor.Text(name)) {
    Ok(cbor.Text(value)) if value != "" -> Ok(value)
    _ -> Error(InvalidSuccessSpec)
  }
}

fn required_duration(
  entries: List(#(cbor.Value, cbor.Value)),
) -> Result(Int, SpecError) {
  case list.key_find(entries, cbor.Text("duration")) {
    Ok(cbor.Uint(value)) if value > 0 -> Ok(value)
    _ -> Error(InvalidSuccessSpec)
  }
}

/// Summary: returns one criterion by its zero-based manifest position.
/// 按 Manifest 中从零开始的位置返回一个 criterion。
pub fn criterion_at(spec: SuccessSpec, index: Int) -> Option(Criterion) {
  spec.criteria
  |> list.drop(index)
  |> list.first
  |> option.from_result
}
