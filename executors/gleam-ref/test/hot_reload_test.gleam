import dispatcher
import gleam/erlang/process
import gleam/option.{None}
import hot_reload.{Applied, RolledBack}
import protocol.{type InvokeMessage, InvokeMessage, Success}
import simplifile

fn invocation(verb: String, args: BitArray) -> InvokeMessage {
  InvokeMessage(
    intent_id: <<1:128>>,
    verb: verb,
    target: "/svc/web",
    args: args,
    deadline: 1_800_000_000_000,
  )
}

fn module_source(verb: String, inverse: String, output: String) -> String {
  "pub fn verbs() -> List(#(String, String)) {\n"
  <> "  [#(\""
  <> verb
  <> "\", \""
  <> inverse
  <> "\")]\n"
  <> "}\n\n"
  <> "pub fn invoke(\n"
  <> "  _verb: String,\n"
  <> "  _target: String,\n"
  <> "  args: BitArray,\n"
  <> "  _deadline: Int,\n"
  <> "  _intent_id: BitArray,\n"
  <> ") -> Result(BitArray, #(String, String)) {\n"
  <> "  Ok("
  <> output
  <> ")\n"
  <> "}\n"
}

fn write_source(directory: String, module: String, source: String) -> Nil {
  let assert Ok(Nil) =
    simplifile.write(directory <> "/" <> module <> ".gleam", source)
  Nil
}

pub fn hot_reload_when_source_is_new_makes_predeclared_verb_visible_test() {
  let directory = temporary_directory()
  let state = hot_reload.new(directory, dispatcher.new(["demo.success"], None))
  let before =
    dispatcher.dispatch(
      hot_reload.registry(state),
      invocation("demo.success", <<0xa0>>),
      hot_reload.invoke,
    )
  assert before
    == Error(protocol.ExecutionError(
      code: "verb_not_registered",
      message: "the verb is not currently loaded",
    ))
  write_source(
    directory,
    "late_success",
    module_source("demo.success", "demo.undo", "args"),
  )
  let #(state, events) = hot_reload.scan(state)
  assert events == [Applied("late_success")]
  let output =
    dispatcher.dispatch(
      hot_reload.registry(state),
      invocation("demo.success", <<0xa0>>),
      hot_reload.invoke,
    )
  assert output == Ok(Success(output: <<0xa0>>, data_write_proof: None))
  let #(_, second_events) = hot_reload.scan(state)
  assert second_events == []
  remove_directory(directory)
}

pub fn hot_reload_when_compilation_fails_keeps_previous_implementation_test() {
  let directory = temporary_directory()
  let state = hot_reload.new(directory, dispatcher.new(["demo.rollback"], None))
  write_source(
    directory,
    "rollback_source",
    module_source("demo.rollback", "demo.undo", "<<1>>"),
  )
  let #(state, events) = hot_reload.scan(state)
  assert events == [Applied("rollback_source")]
  write_source(directory, "rollback_source", "pub fn broken(")
  let #(state, events) = hot_reload.scan(state)
  assert events
    == [
      RolledBack("rollback_source", "source compilation failed"),
    ]
  let output =
    dispatcher.dispatch(
      hot_reload.registry(state),
      invocation("demo.rollback", <<0xa0>>),
      hot_reload.invoke,
    )
  assert output == Ok(Success(output: <<1>>, data_write_proof: None))
  write_source(
    directory,
    "rollback_source",
    module_source("demo.rollback", "demo.undo", "<<2>>"),
  )
  let #(state, events) = hot_reload.scan(state)
  assert events == [Applied("rollback_source")]
  let output =
    dispatcher.dispatch(
      hot_reload.registry(state),
      invocation("demo.rollback", <<0xa0>>),
      hot_reload.invoke,
    )
  assert output == Ok(Success(output: <<2>>, data_write_proof: None))
  remove_directory(directory)
}

pub fn hot_reload_when_inverse_changes_restores_previous_beam_test() {
  let directory = temporary_directory()
  let state = hot_reload.new(directory, dispatcher.new(["demo.guarded"], None))
  write_source(
    directory,
    "inverse_guard",
    module_source("demo.guarded", "demo.undo", "<<3>>"),
  )
  let #(state, events) = hot_reload.scan(state)
  assert events == [Applied("inverse_guard")]
  write_source(
    directory,
    "inverse_guard",
    module_source("demo.guarded", "demo.changed", "<<4>>"),
  )
  let #(state, events) = hot_reload.scan(state)
  assert events
    == [
      RolledBack("inverse_guard", "existing verb inverse contract changed"),
    ]
  let output =
    dispatcher.dispatch(
      hot_reload.registry(state),
      invocation("demo.guarded", <<0xa0>>),
      hot_reload.invoke,
    )
  assert output == Ok(Success(output: <<3>>, data_write_proof: None))
  assert dispatcher.inverse(hot_reload.registry(state), "demo.guarded")
    == Ok("demo.undo")
  remove_directory(directory)
}

pub fn hot_reload_when_beam_is_supplied_loads_without_source_test() {
  let root = temporary_directory()
  let compilation = root <> "/compilation"
  let watched = root <> "/watched"
  let assert Ok(Nil) = simplifile.create_directory_all(compilation)
  let assert Ok(Nil) = simplifile.create_directory_all(watched)
  let source = module_source("demo.binary", "demo.undo", "<<5>>")
  let assert Ok(beam) = compile_source(compilation, "binary_late", source)
  let assert Ok(Nil) =
    simplifile.write_bits(watched <> "/binary_late.beam", beam)
  let state = hot_reload.new(watched, dispatcher.new(["demo.binary"], None))
  let #(state, events) = hot_reload.scan(state)
  assert events == [Applied("binary_late")]
  let output =
    dispatcher.dispatch(
      hot_reload.registry(state),
      invocation("demo.binary", <<0xa0>>),
      hot_reload.invoke,
    )
  assert output == Ok(Success(output: <<5>>, data_write_proof: None))
  remove_directory(root)
}

pub fn hot_reload_when_module_name_overlaps_runtime_rejects_candidate_test() {
  let directory = temporary_directory()
  write_source(
    directory,
    "protocol",
    module_source("demo.core", "demo.undo", "args"),
  )
  let state = hot_reload.new(directory, dispatcher.new(["demo.core"], None))
  let #(state, events) = hot_reload.scan(state)
  assert events
    == [
      RolledBack("protocol", "module name overlaps an existing runtime module"),
    ]
  let output =
    dispatcher.dispatch(
      hot_reload.registry(state),
      invocation("demo.core", <<0xa0>>),
      hot_reload.invoke,
    )
  assert output
    == Error(protocol.ExecutionError(
      code: "verb_not_registered",
      message: "the verb is not currently loaded",
    ))
  remove_directory(directory)
}

pub fn hot_reload_when_requests_arrive_during_scan_preserves_mailbox_order_test() {
  let directory = temporary_directory()
  let requests = process.new_subject()
  let _sender =
    process.spawn_unlinked(fn() {
      process.send(requests, invocation("demo.queued", <<1>>))
      process.send(requests, invocation("demo.queued", <<2>>))
    })
  write_source(
    directory,
    "queued_module",
    module_source("demo.queued", "demo.undo", "args"),
  )
  let state = hot_reload.new(directory, dispatcher.new(["demo.queued"], None))
  let #(state, events) = hot_reload.scan(state)
  assert events == [Applied("queued_module")]
  let assert Ok(first) = process.receive(requests, 0)
  let assert Ok(second) = process.receive(requests, 0)
  let first_output =
    dispatcher.dispatch(hot_reload.registry(state), first, hot_reload.invoke)
  let second_output =
    dispatcher.dispatch(hot_reload.registry(state), second, hot_reload.invoke)
  assert first_output == Ok(Success(output: <<1>>, data_write_proof: None))
  assert second_output == Ok(Success(output: <<2>>, data_write_proof: None))
  remove_directory(directory)
}

@external(erlang, "hot_reload_ffi", "compile_source")
fn compile_source(
  directory: String,
  module: String,
  source: String,
) -> Result(BitArray, String)

@external(erlang, "hot_reload_test_ffi", "temporary_directory")
fn temporary_directory() -> String

@external(erlang, "hot_reload_test_ffi", "remove_directory")
fn remove_directory(directory: String) -> Nil
