//// Pure rollback-policy narrowing and inverse-argument validation.
//// 纯回滚策略收窄与逆操作参数校验。

import cbor_gleam as cbor
import gleam/list
import gleam/result
import gleam/string
import intent

/// Summary: dispatch contract for one validated inverse operation.
/// 一个已校验逆操作的派发契约。
pub type InverseKind {
  RegisteredInverse
  ConfigRestore
  ServiceControl
  SnapshotReplace
  QuarantineRestore
}

/// Summary: validated inverse name, arguments and execution boundary.
/// 已校验的逆操作名称、参数与执行边界。
pub type InversePlan {
  InversePlan(name: String, args: BitArray, kind: InverseKind)
}

/// Summary: unsafe or incomplete compensation declarations are rejected closed.
/// 不安全或不完整的补偿声明一律拒绝。
pub type CompensationError {
  InvalidInverse
  UnsafeDataInverse
  InvalidInverseArguments
}

/// Summary: narrows a goal rollback request by every relevant service-author policy.
/// 使用所有相关服务作者策略收窄 Goal 回滚请求。
/// Invariants: abort and unknown values disable automation; a goal cannot upgrade them.
/// 不变量：abort 与未知值都禁用自动化；Goal 不得将其升级。
pub fn effective_rollback(
  rollback_requested: Bool,
  policy_defaults: List(String),
) -> Bool {
  rollback_requested
  && list.all(policy_defaults, fn(policy) { policy == "rollback" })
}

/// Summary: validates an action inverse before execution, allowing only data snapshots to be unresolved.
/// 在执行前校验动作逆操作，仅允许数据快照引用暂缺。
/// Invariants: non-data inverses are complete immediately; data inverses are closed
/// snapshot-restore templates without a snapshot_id field. 非数据逆操作立即完整；
/// 数据逆操作是不含 snapshot_id 的封闭快照恢复模板。
pub fn validate_inverse_template(
  original: intent.Intent,
  inverse_args: BitArray,
) -> Result(Nil, CompensationError) {
  case original.touches_data {
    False -> inverse_plan(original, inverse_args) |> result.replace(Nil)
    True -> {
      use completed <- result.try(complete_snapshot_template(
        original,
        inverse_args,
        "00000000000000000000000000",
      ))
      inverse_plan(original, completed) |> result.replace(Nil)
    }
  }
}

/// Summary: binds an authenticated Agent snapshot reference into one durable inverse template.
/// 将经认证的 Agent 快照引用绑定到一个持久逆操作模板。
/// Returns: complete deterministic inverse arguments validated by the ordinary compensation path.
/// 返回经普通补偿路径校验的完整确定性逆操作参数。
pub fn bind_snapshot(
  original: intent.Intent,
  inverse_args: BitArray,
  snapshot_id: String,
) -> Result(BitArray, CompensationError) {
  case original.touches_data {
    False -> Error(InvalidInverseArguments)
    True -> complete_snapshot_template(original, inverse_args, snapshot_id)
  }
}

fn complete_snapshot_template(
  original: intent.Intent,
  inverse_args: BitArray,
  snapshot_id: String,
) -> Result(BitArray, CompensationError) {
  use name <- result.try(inverse_name(original.saga.compensation))
  use kind <- result.try(case inverse_kind(original, name) {
    Ok(SnapshotReplace) -> Ok(SnapshotReplace)
    Ok(QuarantineRestore) -> Ok(QuarantineRestore)
    _ -> Error(UnsafeDataInverse)
  })
  use decoded <- result.try(
    cbor.decode(inverse_args) |> result.replace_error(InvalidInverseArguments),
  )
  case decoded {
    cbor.Map(entries) ->
      case list.key_find(entries, cbor.Text("snapshot_id")) {
        Ok(_) -> Error(InvalidInverseArguments)
        Error(Nil) -> {
          let completed =
            cbor.encode(
              cbor.Map([
                #(cbor.Text("snapshot_id"), cbor.Text(snapshot_id)),
                ..entries
              ]),
            )
          use _ <- result.try(inverse_plan(original, completed))
          Ok(completed)
        }
      }
    _ -> Error(InvalidInverseArguments)
  }
  |> result.try(fn(completed) {
    case kind {
      SnapshotReplace | QuarantineRestore -> Ok(completed)
      _ -> Error(UnsafeDataInverse)
    }
  })
}

/// Summary: validates the registered inverse and its durable arguments without IO.
/// 不执行 IO，校验注册逆操作及其持久参数。
/// Invariants: data writes may only use the compiled SQLite restore capabilities;
/// configuration restoration must reference the original idempotency key.
/// 不变量：数据写入只能使用内置 SQLite 恢复能力；配置恢复必须引用原幂等键。
pub fn inverse_plan(
  original: intent.Intent,
  inverse_args: BitArray,
) -> Result(InversePlan, CompensationError) {
  use name <- result.try(inverse_name(original.saga.compensation))
  use kind <- result.try(inverse_kind(original, name))
  use _ <- result.try(validate_arguments(original, kind, inverse_args))
  Ok(InversePlan(name:, args: inverse_args, kind:))
}

fn inverse_name(
  compensation: List(String),
) -> Result(String, CompensationError) {
  case compensation {
    [name] if name != "" -> Ok(name)
    _ -> Error(InvalidInverse)
  }
}

fn inverse_kind(
  original: intent.Intent,
  name: String,
) -> Result(InverseKind, CompensationError) {
  let kind = case name {
    "config-restore" -> ConfigRestore
    "service-stop" | "service-start" -> ServiceControl
    "snapshot-replace" -> SnapshotReplace
    "quarantine-restore" -> QuarantineRestore
    _ -> RegisteredInverse
  }
  case kind, original.touches_data {
    SnapshotReplace, True | QuarantineRestore, True -> Ok(kind)
    _, True -> Error(UnsafeDataInverse)
    _, False -> Ok(kind)
  }
}

fn validate_arguments(
  original: intent.Intent,
  kind: InverseKind,
  args: BitArray,
) -> Result(Nil, CompensationError) {
  use decoded <- result.try(
    cbor.decode(args) |> result.replace_error(InvalidInverseArguments),
  )
  case decoded {
    cbor.Map(entries) -> validate_fields(original, kind, entries)
    _ -> Error(InvalidInverseArguments)
  }
}

fn validate_fields(
  original: intent.Intent,
  kind: InverseKind,
  entries: List(#(cbor.Value, cbor.Value)),
) -> Result(Nil, CompensationError) {
  case kind {
    RegisteredInverse -> Ok(Nil)
    ServiceControl ->
      case entries {
        [] -> Ok(Nil)
        _ -> Error(InvalidInverseArguments)
      }
    ConfigRestore ->
      case entries {
        [#(cbor.Text("source_key"), cbor.Text(source))]
          if source == original.idempotency_key
        -> Ok(Nil)
        _ -> Error(InvalidInverseArguments)
      }
    SnapshotReplace | QuarantineRestore -> {
      use service <- required_text(entries, "service")
      use snapshot_id <- required_text(entries, "snapshot_id")
      let expected_count = case kind {
        SnapshotReplace -> 3
        _ -> 2
      }
      let has_valid_unit = case kind {
        SnapshotReplace ->
          case list.key_find(entries, cbor.Text("unit")) {
            Ok(cbor.Text(unit)) ->
              string.ends_with(unit, ".service") && string.length(unit) > 8
            _ -> False
          }
        _ -> True
      }
      case
        list.length(entries) == expected_count
        && original.target == "/svc/" <> service
        && has_valid_unit
        && is_canonical_ulid(snapshot_id)
      {
        True -> Ok(Nil)
        False -> Error(InvalidInverseArguments)
      }
    }
  }
}

fn required_text(
  entries: List(#(cbor.Value, cbor.Value)),
  name: String,
  next: fn(String) -> Result(Nil, CompensationError),
) -> Result(Nil, CompensationError) {
  case list.key_find(entries, cbor.Text(name)) {
    Ok(cbor.Text(value)) if value != "" -> next(value)
    _ -> Error(InvalidInverseArguments)
  }
}

fn is_canonical_ulid(value: String) -> Bool {
  let characters = string.to_graphemes(value)
  string.length(value) == 26
  && case string.first(value) {
    Ok(first) -> string.contains("01234567", first)
    Error(Nil) -> False
  }
  && list.all(characters, fn(character) {
    string.contains("0123456789ABCDEFGHJKMNPQRSTVWXYZ", character)
  })
}
