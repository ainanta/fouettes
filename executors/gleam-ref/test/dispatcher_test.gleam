import dispatcher.{InverseChanged, ModuleVerbsChanged, VerbNotAllowed}
import gleam/option.{None, Some}
import protocol.{
  type ExecutionError, type InvokeMessage, ExecutionError, InvokeMessage,
  Success,
}
import sample_verbs

fn invocation(verb: String) -> InvokeMessage {
  InvokeMessage(
    intent_id: <<0:128>>,
    verb: verb,
    target: "/svc/web",
    args: <<0xa0>>,
    deadline: 1_800_000_000_000,
  )
}

fn unused_external(
  _module: String,
  _invoke: InvokeMessage,
) -> Result(BitArray, ExecutionError) {
  Error(ExecutionError(code: "unexpected_external_call", message: ""))
}

pub fn dispatcher_when_verb_is_unknown_returns_structured_failure_test() {
  let registry = dispatcher.new(["demo.echo"], None)
  assert dispatcher.dispatch(
      registry,
      invocation("demo.missing"),
      unused_external,
    )
    == Error(ExecutionError(
      code: "verb_not_registered",
      message: "the verb is not currently loaded",
    ))
}

pub fn dispatcher_when_echo_is_registered_returns_opaque_arguments_test() {
  let registry = dispatcher.new(["demo.echo"], None)
  assert dispatcher.dispatch(registry, invocation("demo.echo"), unused_external)
    == Ok(Success(output: <<0xa0>>, data_write_proof: None))
}

pub fn dispatcher_when_external_module_loads_uses_injected_boundary_test() {
  let registry = dispatcher.new(["demo.late"], None)
  let assert Ok(registry) =
    dispatcher.install_external(registry, "late", [#("demo.late", "demo.undo")])
  let external = fn(module: String, invoke: InvokeMessage) -> Result(
    BitArray,
    ExecutionError,
  ) {
    assert module == "late"
    Ok(invoke.args)
  }
  assert dispatcher.dispatch(registry, invocation("demo.late"), external)
    == Ok(Success(output: <<0xa0>>, data_write_proof: None))
  assert dispatcher.inverse(registry, "demo.late") == Ok("demo.undo")
}

pub fn dispatcher_when_inverse_changes_rejects_whole_candidate_test() {
  let registry = dispatcher.new(["demo.echo"], None)
  assert dispatcher.install_external(registry, "changed", [
      #("demo.echo", "demo.other"),
    ])
    == Error(InverseChanged("demo.echo"))
  assert dispatcher.inverse(registry, "demo.echo") == Ok("demo.undo")
}

pub fn dispatcher_when_module_verb_set_changes_rejects_reload_test() {
  let registry = dispatcher.new(["demo.one", "demo.two"], None)
  let assert Ok(registry) =
    dispatcher.install_external(registry, "changing", [
      #("demo.one", "demo.undo"),
    ])
  assert dispatcher.install_external(registry, "changing", [
      #("demo.one", "demo.undo"),
      #("demo.two", "demo.undo"),
    ])
    == Error(ModuleVerbsChanged("changing"))
}

pub fn dispatcher_when_verb_is_not_allowlisted_rejects_module_test() {
  let registry = dispatcher.new(["demo.echo"], None)
  assert dispatcher.install_external(registry, "outside", [
      #("demo.outside", "demo.undo"),
    ])
    == Error(VerbNotAllowed("demo.outside"))
}

pub fn dispatcher_when_sample_verbs_load_preserves_inverses_and_rejects_wrong_target_test() {
  let config =
    sample_verbs.Config(root: "/sample", runtime: "/runtime", server: "/server")
  let registry =
    dispatcher.new(
      ["svc.deploy", "svc.rollback-deploy", "db.write"],
      Some(config),
    )
  assert dispatcher.inverse(registry, "svc.deploy") == Ok("svc.rollback-deploy")
  assert dispatcher.inverse(registry, "svc.rollback-deploy") == Ok("svc.deploy")
  assert dispatcher.inverse(registry, "db.write") == Ok("snapshot-replace")
  assert dispatcher.dispatch(registry, invocation("db.write"), unused_external)
    == Error(ExecutionError(
      code: "invalid_target",
      message: "sample verb target is invalid",
    ))
}
