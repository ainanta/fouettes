//// Serialized directory scanning and transactional BEAM module replacement.
//// 串行目录扫描与事务化 BEAM 模块替换。

import dispatcher.{type Registry}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/set.{type Set}
import gleam/string
import protocol.{type ExecutionError, type InvokeMessage, ExecutionError}

const max_known_modules = 128

const max_module_name_length = 64

/// Summary: one regular module file read from the watched directory.
/// 从监听目录读取的一个普通模块文件。
pub type ModuleSource {
  ModuleSource(
    name: String,
    extension: String,
    digest: BitArray,
    content: BitArray,
  )
}

/// Summary: current registry, loaded binaries and idempotent file snapshots.
/// 当前注册表、已加载二进制及幂等文件快照。
pub type HotReload {
  HotReload(
    directory: String,
    registry: Registry,
    snapshots: Dict(String, #(String, BitArray)),
    modules: Dict(String, BitArray),
    known_modules: Set(String),
  )
}

/// Summary: observable reload outcome; rollback failure makes the instance unhealthy.
/// 可观测重载结果；回滚失败会使实例进入不健康状态。
pub type ReloadEvent {
  Applied(module: String)
  RolledBack(module: String, reason: String)
  RollbackFailed(module: String)
}

/// Summary: creates an empty watcher around an existing registry.
/// 围绕现有注册表创建空监听器。
pub fn new(directory: String, registry: Registry) -> HotReload {
  HotReload(
    directory: directory,
    registry: registry,
    snapshots: dict.new(),
    modules: dict.new(),
    known_modules: set.new(),
  )
}

/// Summary: returns the currently active registry.
/// 返回当前生效注册表。
pub fn registry(state: HotReload) -> Registry {
  state.registry
}

/// Summary: scans once, applying each changed module serially and idempotently.
/// 串行且幂等地扫描并应用每个变更模块。
/// Concurrency: the caller serializes scans with invocation dispatch; queued requests remain in its mailbox.
/// 并发：调用方将扫描与调用分发串行化；排队请求保留在邮箱中。
pub fn scan(state: HotReload) -> #(HotReload, List(ReloadEvent)) {
  case scan_directory(state.directory) {
    Error(#(module, reason)) -> #(state, [RolledBack(module, reason)])
    Ok(sources) -> {
      let present = set.from_list(list.map(sources, snapshot_key))
      let snapshots =
        dict.filter(state.snapshots, fn(key, _) { set.contains(present, key) })
      let counts =
        list.fold(sources, dict.new(), fn(acc, source) {
          dict.upsert(acc, source.name, fn(count) {
            case count {
              Some(value) -> value + 1
              None -> 1
            }
          })
        })
      let initial = HotReload(..state, snapshots: snapshots)
      let #(final, events) =
        list.fold(sources, #(initial, []), fn(acc, source) {
          let #(current, events) = acc
          case dict.get(current.snapshots, snapshot_key(source)) {
            Ok(#(extension, digest))
              if extension == source.extension && digest == source.digest
            -> #(current, events)
            _ -> {
              let current = remember_snapshot(current, source)
              let count = case dict.get(counts, source.name) {
                Ok(value) -> value
                Error(Nil) -> 0
              }
              let #(next, event) = apply_source(current, source, count)
              #(next, [event, ..events])
            }
          }
        })
      #(final, list.reverse(events))
    }
  }
}

/// Summary: invokes one loaded external module through the bounded ABI.
/// 通过有界 ABI 调用一个已加载外部模块。
/// Errors: module exceptions and malformed returns become `plugin_invoke_failed`.
/// 模块异常与非法返回值转换为 `plugin_invoke_failed`。
pub fn invoke(
  module: String,
  invocation: InvokeMessage,
) -> Result(BitArray, ExecutionError) {
  case invoke_module(module, invocation) {
    Ok(output) -> Ok(output)
    Error(#(code, message)) -> Error(ExecutionError(code:, message:))
  }
}

/// Summary: reports whether any event requires supervisor termination.
/// 报告是否存在需要 supervisor 终止实例的事件。
pub fn has_rollback_failure(events: List(ReloadEvent)) -> Bool {
  list.any(events, fn(event) {
    case event {
      RollbackFailed(_) -> True
      _ -> False
    }
  })
}

/// Summary: converts a reload event to a non-secret health diagnostic.
/// 将重载事件转换为非机密健康诊断。
pub fn event_message(event: ReloadEvent) -> String {
  case event {
    Applied(module) -> "hot_reload_applied module=" <> display_module(module)
    RolledBack(module, reason) ->
      "hot_reload_rolled_back module="
      <> display_module(module)
      <> " reason="
      <> reason
    RollbackFailed(module) ->
      "hot_reload_rollback_failed module=" <> display_module(module)
  }
}

fn apply_source(
  state: HotReload,
  source: ModuleSource,
  count: Int,
) -> #(HotReload, ReloadEvent) {
  case count {
    1 -> apply_single_source(state, source)
    _ -> #(
      state,
      RolledBack(source.name, "source and binary module names are ambiguous"),
    )
  }
}

fn apply_single_source(
  state: HotReload,
  source: ModuleSource,
) -> #(HotReload, ReloadEvent) {
  case validate_module_name(source.name) {
    False -> #(state, RolledBack(source.name, "invalid module name"))
    True ->
      case validate_module_identity(state, source.name) {
        Error(reason) -> #(state, RolledBack(source.name, reason))
        Ok(Nil) -> {
          let candidate = case source.extension {
            ".beam" -> Ok(source.content)
            ".gleam" ->
              compile_source(state.directory, source.name, source.content)
            _ -> Error("unsupported module extension")
          }
          case candidate {
            Error(reason) -> #(state, RolledBack(source.name, reason))
            Ok(beam) -> stage_beam(state, source.name, beam)
          }
        }
      }
  }
}

fn validate_module_identity(
  state: HotReload,
  module: String,
) -> Result(Nil, String) {
  case dict.has_key(state.modules, module) || module_is_unloaded(module) {
    False -> Error("module name overlaps an existing runtime module")
    True ->
      case
        set.contains(state.known_modules, module)
        || set.size(state.known_modules) < max_known_modules
      {
        True -> Ok(Nil)
        False -> Error("module identity limit exceeded")
      }
  }
}

fn stage_beam(
  state: HotReload,
  module: String,
  beam: BitArray,
) -> #(HotReload, ReloadEvent) {
  case load_module(module, beam) {
    Error(reason) -> #(state, RolledBack(module, reason))
    Ok(Nil) -> {
      let validation = {
        use descriptors <- result.try(module_descriptors(module))
        dispatcher.install_external(state.registry, module, descriptors)
        |> result.map_error(dispatcher.describe_error)
      }
      case validation {
        Ok(registry) -> #(
          HotReload(
            ..state,
            registry: registry,
            modules: dict.insert(state.modules, module, beam),
            known_modules: set.insert(state.known_modules, module),
          ),
          Applied(module),
        )
        Error(reason) -> rollback(state, module, reason)
      }
    }
  }
}

fn rollback(
  state: HotReload,
  module: String,
  reason: String,
) -> #(HotReload, ReloadEvent) {
  let restored = case dict.get(state.modules, module) {
    Ok(previous) -> load_module(module, previous)
    Error(Nil) -> remove_module(module)
  }
  case restored {
    Ok(Nil) -> #(state, RolledBack(module, reason))
    Error(_) -> #(state, RollbackFailed(module))
  }
}

fn snapshot_key(source: ModuleSource) -> String {
  source.name <> source.extension
}

fn remember_snapshot(state: HotReload, source: ModuleSource) -> HotReload {
  HotReload(
    ..state,
    snapshots: dict.insert(state.snapshots, snapshot_key(source), #(
      source.extension,
      source.digest,
    )),
  )
}

fn validate_module_name(name: String) -> Bool {
  let graphemes = string.to_graphemes(name)
  case graphemes {
    [first, ..rest] ->
      string.length(name) <= max_module_name_length
      && is_lowercase(first)
      && list.all(rest, fn(character) {
        is_lowercase(character) || is_digit(character) || character == "_"
      })
    [] -> False
  }
}

fn is_lowercase(character: String) -> Bool {
  string.compare(character, "a") != order.Lt
  && string.compare(character, "z") != order.Gt
}

fn is_digit(character: String) -> Bool {
  string.compare(character, "0") != order.Lt
  && string.compare(character, "9") != order.Gt
}

fn display_module(module: String) -> String {
  module
  |> string.to_graphemes
  |> list.take(max_module_name_length)
  |> list.map(fn(character) {
    case is_lowercase(character) || is_digit(character) || character == "_" {
      True -> character
      False -> "_"
    }
  })
  |> string.concat
}

@external(erlang, "hot_reload_ffi", "scan_directory")
fn scan_directory(
  directory: String,
) -> Result(List(ModuleSource), #(String, String))

@external(erlang, "hot_reload_ffi", "compile_source")
fn compile_source(
  directory: String,
  module: String,
  source: BitArray,
) -> Result(BitArray, String)

@external(erlang, "hot_reload_ffi", "load_module")
fn load_module(module: String, beam: BitArray) -> Result(Nil, String)

@external(erlang, "hot_reload_ffi", "remove_module")
fn remove_module(module: String) -> Result(Nil, String)

@external(erlang, "hot_reload_ffi", "module_is_unloaded")
fn module_is_unloaded(module: String) -> Bool

@external(erlang, "hot_reload_ffi", "module_descriptors")
fn module_descriptors(module: String) -> Result(List(#(String, String)), String)

@external(erlang, "hot_reload_ffi", "invoke_module")
fn invoke_module(
  module: String,
  invocation: InvokeMessage,
) -> Result(BitArray, #(String, String))
