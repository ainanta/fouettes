//// Pure verb registry, dispatch decisions and inverse-contract checks.
//// 纯 verb 注册表、分发决策与 inverse 契约校验。

import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import protocol.{
  type ExecutionError, type InvokeMessage, type ResultOutcome, ExecutionError,
  Success,
}
import sample_verbs.{type Config as SampleConfig}

/// Summary: built-in reference verbs with fixed inverse relationships.
/// 具有固定 inverse 关系的内置参考 verb。
pub type BuiltinVerb {
  Echo
  Sample
}

/// Summary: resolved implementation for one registered verb.
/// 一个已注册 verb 解析出的实现。
pub type Handler {
  Builtin(BuiltinVerb)
  External(module: String)
}

/// Summary: immutable registry of allowed, loaded and external verb handlers.
/// 允许、已加载及外部 verb 处理器的不可变注册表。
pub type Registry {
  Registry(
    allowed: List(String),
    handlers: Dict(String, Handler),
    inverses: Dict(String, String),
    module_verbs: Dict(String, List(String)),
    sample: Option(SampleConfig),
  )
}

/// Summary: stable registry rejection categories for hot reload.
/// 热加载使用的稳定注册表拒绝类别。
pub type RegistryError {
  VerbNotAllowed(String)
  EmptyInverse(String)
  InverseChanged(String)
  DuplicateVerb(String)
  VerbOwnedByAnotherModule(String)
  ModuleVerbsChanged(String)
}

/// Summary: creates a registry containing only allowed built-in verbs.
/// 创建仅包含已允许内置 verb 的注册表。
/// Invariants: the allowed order is preserved for the register handshake.
/// 不变量：允许列表顺序原样保留用于 register 握手。
pub fn new(allowed: List(String), sample: Option(SampleConfig)) -> Registry {
  let empty =
    Registry(
      allowed: allowed,
      handlers: dict.new(),
      inverses: dict.new(),
      module_verbs: dict.new(),
      sample: sample,
    )
  empty
  |> install_builtin("demo.echo", "demo.undo", Echo)
  |> install_builtin("demo.undo", "demo.echo", Echo)
  |> install_builtin("svc.deploy", "svc.rollback-deploy", Sample)
  |> install_builtin("svc.rollback-deploy", "svc.deploy", Sample)
  |> install_builtin("svc.stop", "svc.start", Sample)
  |> install_builtin("svc.start", "svc.stop", Sample)
  |> install_builtin("svc.healthy", "svc.healthy", Sample)
  |> install_builtin("db.write", "snapshot-replace", Sample)
}

/// Summary: returns the configured verb allowlist in handshake order.
/// 按握手顺序返回配置的 verb 白名单。
pub fn allowed_verbs(registry: Registry) -> List(String) {
  registry.allowed
}

/// Summary: returns the immutable inverse declared for a loaded verb.
/// 返回已加载 verb 声明的不可变 inverse。
pub fn inverse(registry: Registry, verb: String) -> Result(String, Nil) {
  dict.get(registry.inverses, verb)
}

/// Summary: dispatches one invocation through a resolved built-in or injected external boundary.
/// 通过解析出的内置实现或注入的外部边界分发一次调用。
/// Errors: an unknown verb returns `verb_not_registered`; external failures remain structured.
/// 未知 verb 返回 `verb_not_registered`；外部失败保持结构化。
pub fn dispatch(
  registry: Registry,
  invoke: InvokeMessage,
  external: fn(String, InvokeMessage) -> Result(BitArray, ExecutionError),
) -> Result(ResultOutcome, ExecutionError) {
  use handler <- result.try(
    dict.get(registry.handlers, invoke.verb)
    |> result.replace_error(ExecutionError(
      code: "verb_not_registered",
      message: "the verb is not currently loaded",
    )),
  )
  case handler {
    Builtin(Echo) -> Ok(Success(output: invoke.args, data_write_proof: None))
    Builtin(Sample) ->
      case registry.sample {
        Some(config) -> sample_verbs.invoke(config, invoke)
        None ->
          Error(ExecutionError(
            code: "sample_not_configured",
            message: "sample verb paths are not configured",
          ))
      }
    External(module) ->
      result.map(external(module, invoke), fn(output) {
        Success(output:, data_write_proof: None)
      })
  }
}

/// Summary: atomically validates and installs one external module's verb descriptors.
/// 原子校验并安装一个外部模块的 verb 描述符。
/// Invariants: existing inverse contracts and a loaded module's verb set cannot change;
/// validation failure returns the original registry unchanged.
/// 不变量：既有 inverse 契约与已加载模块的 verb 集合不得改变；校验失败返回原注册表。
pub fn install_external(
  registry: Registry,
  module: String,
  descriptors: List(#(String, String)),
) -> Result(Registry, RegistryError) {
  use Nil <- result.try(validate_descriptors(registry, module, descriptors))
  let names = descriptor_names(descriptors)
  let handlers =
    list.fold(descriptors, registry.handlers, fn(acc, descriptor) {
      dict.insert(acc, descriptor.0, External(module))
    })
  let inverses =
    list.fold(descriptors, registry.inverses, fn(acc, descriptor) {
      dict.insert(acc, descriptor.0, descriptor.1)
    })
  Ok(
    Registry(
      ..registry,
      handlers: handlers,
      inverses: inverses,
      module_verbs: dict.insert(registry.module_verbs, module, names),
    ),
  )
}

fn install_builtin(
  registry: Registry,
  verb: String,
  inverse: String,
  implementation: BuiltinVerb,
) -> Registry {
  case list.contains(registry.allowed, verb) {
    False -> registry
    True ->
      Registry(
        ..registry,
        handlers: dict.insert(registry.handlers, verb, Builtin(implementation)),
        inverses: dict.insert(registry.inverses, verb, inverse),
      )
  }
}

fn validate_descriptors(
  registry: Registry,
  module: String,
  descriptors: List(#(String, String)),
) -> Result(Nil, RegistryError) {
  let names = descriptor_names(descriptors)
  use Nil <- result.try(
    case set.size(set.from_list(names)) == list.length(names) {
      True -> Ok(Nil)
      False -> Error(DuplicateVerb(module))
    },
  )
  use Nil <- result.try(case dict.get(registry.module_verbs, module) {
    Ok(previous) if previous != names -> Error(ModuleVerbsChanged(module))
    _ -> Ok(Nil)
  })
  list.try_each(descriptors, fn(descriptor) {
    let #(verb, inverse) = descriptor
    use Nil <- result.try(case list.contains(registry.allowed, verb) {
      True -> Ok(Nil)
      False -> Error(VerbNotAllowed(verb))
    })
    use Nil <- result.try(case inverse == "" {
      True -> Error(EmptyInverse(verb))
      False -> Ok(Nil)
    })
    use Nil <- result.try(case dict.get(registry.inverses, verb) {
      Ok(previous) if previous != inverse -> Error(InverseChanged(verb))
      _ -> Ok(Nil)
    })
    case dict.get(registry.handlers, verb) {
      Ok(External(owner)) if owner != module ->
        Error(VerbOwnedByAnotherModule(verb))
      _ -> Ok(Nil)
    }
  })
}

fn descriptor_names(descriptors: List(#(String, String))) -> List(String) {
  descriptors
  |> list.map(fn(descriptor) { descriptor.0 })
  |> list.sort(string.compare)
}

/// Summary: renders a stable non-secret reload rejection reason.
/// 渲染稳定的非机密重载拒绝原因。
pub fn describe_error(error: RegistryError) -> String {
  case error {
    VerbNotAllowed(_) -> "verb is outside the configured allowlist"
    EmptyInverse(_) -> "verb inverse must not be empty"
    InverseChanged(_) -> "existing verb inverse contract changed"
    DuplicateVerb(_) -> "module declares a duplicate verb"
    VerbOwnedByAnotherModule(_) -> "verb is owned by another external module"
    ModuleVerbsChanged(_) -> "loaded module verb set changed"
  }
}
