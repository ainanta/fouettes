//// Gleam reference executor runtime over the supervised stdio frame protocol.
//// 基于受监管 stdio 帧协议的 Gleam 参考 executor 运行时。

import config
import dispatcher.{type Registry}
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import hot_reload.{type HotReload}
import protocol.{
  type ExecutorMessage, type InvokeMessage, Failure, Health, HealthMessage,
  Healthy, Invoke, Progress, ProgressMessage, Register, RegisterMessage, Result,
  ResultMessage, Unhealthy,
}
import sample_verbs

type RuntimeMessage {
  ReaderFrame(BitArray)
  ReaderClosed
  ScanModules
  WriterFailed
}

/// Summary: stdio failures returned by the Erlang transport boundary.
/// Erlang 传输边界返回的 stdio 失败。
pub type ReadError {
  Eof
  Truncated
  FrameTooLarge
  ReadFailed
  WriteFailed
}

/// Summary: starts the executor and never writes diagnostics to protocol stdout.
/// 启动 executor，诊断信息绝不写入协议 stdout。
/// Side effects: consumes stdio, starts bounded reader/writer/timer processes and reloads modules.
/// 副作用：消费 stdio，启动有界读写与定时进程，并重载模块。
pub fn main() -> Nil {
  case prepare_stdio() {
    Error(reason) -> {
      io.println_error("executor stdio setup error: " <> reason)
      exit_failure(2)
    }
    Ok(Nil) ->
      case config.parse(plain_arguments()) {
        Error(reason) -> {
          io.println_error("executor configuration error: " <> reason)
          exit_failure(2)
        }
        Ok(configuration) -> run(configuration)
      }
  }
}

fn run(configuration: config.Config) -> Nil {
  let registration =
    Register(RegisterMessage(
      executor: configuration.executor,
      executor_version: config.executor_version,
      verbs: configuration.verbs,
    ))
  case protocol.encode(registration) {
    Error(_) -> Nil
    Ok(body) ->
      case write_frame(body) {
        Error(_) -> Nil
        Ok(Nil) -> run_registered(configuration)
      }
  }
}

fn run_registered(configuration: config.Config) -> Nil {
  let runtime = process.new_subject()
  let writer = start_writer(runtime)
  let _health_pid =
    process.spawn_unlinked(fn() {
      health_loop(writer, configuration.health_interval_ms)
    })
  let sample = case
    configuration.sample_root,
    configuration.sample_runtime,
    configuration.sample_server
  {
    option.Some(root), option.Some(runtime), option.Some(server) ->
      option.Some(sample_verbs.Config(root:, runtime:, server:))
    _, _, _ -> option.None
  }
  let base = dispatcher.new(configuration.verbs, sample)
  let #(registry, watcher, events) = case configuration.hot_reload_directory {
    Some(directory) -> {
      let #(state, events) = hot_reload.scan(hot_reload.new(directory, base))
      #(hot_reload.registry(state), Some(state), events)
    }
    None -> #(base, None, [])
  }
  report_reload_events(writer, events)
  case hot_reload.has_rollback_failure(events) {
    True -> Nil
    False -> {
      let _reader_pid = process.spawn_unlinked(fn() { reader_loop(runtime) })
      case watcher {
        Some(_) -> {
          let _scanner_pid =
            process.spawn_unlinked(fn() {
              scanner_loop(runtime, configuration.reload_interval_ms)
            })
          Nil
        }
        None -> Nil
      }
      runtime_loop(
        runtime,
        writer,
        registry,
        watcher,
        configuration.invoke_delay_ms,
      )
    }
  }
}

fn runtime_loop(
  runtime: Subject(RuntimeMessage),
  writer: Subject(ExecutorMessage),
  registry: Registry,
  watcher: Option(HotReload),
  invoke_delay_ms: Int,
) -> Nil {
  case process.receive_forever(runtime) {
    ReaderClosed | WriterFailed -> Nil
    ScanModules -> {
      let #(registry, watcher, events) = case watcher {
        Some(state) -> {
          let #(next, events) = hot_reload.scan(state)
          #(hot_reload.registry(next), Some(next), events)
        }
        None -> #(registry, None, [])
      }
      report_reload_events(writer, events)
      case hot_reload.has_rollback_failure(events) {
        True -> Nil
        False ->
          runtime_loop(runtime, writer, registry, watcher, invoke_delay_ms)
      }
    }
    ReaderFrame(body) ->
      case protocol.decode(body) {
        Ok(Invoke(invocation)) -> {
          handle_invoke(writer, registry, invocation, invoke_delay_ms)
          runtime_loop(runtime, writer, registry, watcher, invoke_delay_ms)
        }
        _ -> Nil
      }
  }
}

fn handle_invoke(
  writer: Subject(ExecutorMessage),
  registry: Registry,
  invocation: InvokeMessage,
  invoke_delay_ms: Int,
) -> Nil {
  send(
    writer,
    Progress(ProgressMessage(
      intent_id: invocation.intent_id,
      percent: 0,
      message: "invocation started",
    )),
  )
  case invoke_delay_ms {
    0 -> Nil
    delay -> process.sleep(delay)
  }
  let outcome = dispatcher.dispatch(registry, invocation, hot_reload.invoke)
  case outcome {
    Ok(outcome) -> {
      send(
        writer,
        Progress(ProgressMessage(
          intent_id: invocation.intent_id,
          percent: 100,
          message: "invocation completed",
        )),
      )
      send(
        writer,
        Result(ResultMessage(intent_id: invocation.intent_id, outcome:)),
      )
    }
    Error(error) ->
      send(
        writer,
        Result(ResultMessage(
          intent_id: invocation.intent_id,
          outcome: Failure(error:),
        )),
      )
  }
}

fn report_reload_events(
  writer: Subject(ExecutorMessage),
  events: List(hot_reload.ReloadEvent),
) -> Nil {
  list.each(events, fn(event) {
    let status = case event {
      hot_reload.RollbackFailed(_) -> Unhealthy
      _ -> Healthy
    }
    send(
      writer,
      Health(HealthMessage(
        status: status,
        message: hot_reload.event_message(event),
      )),
    )
  })
}

fn send(writer: Subject(ExecutorMessage), message: ExecutorMessage) -> Nil {
  process.send(writer, message)
}

fn start_writer(runtime: Subject(RuntimeMessage)) -> Subject(ExecutorMessage) {
  let ready = process.new_subject()
  let _writer_pid =
    process.spawn_unlinked(fn() {
      let writer = process.new_subject()
      process.send(ready, writer)
      writer_loop(writer, runtime)
    })
  process.receive_forever(ready)
}

fn writer_loop(
  writer: Subject(ExecutorMessage),
  runtime: Subject(RuntimeMessage),
) -> Nil {
  let message = process.receive_forever(writer)
  case protocol.encode(message) {
    Ok(body) ->
      case write_frame(body) {
        Ok(Nil) -> writer_loop(writer, runtime)
        Error(_) -> {
          io.println_error("executor stdout write failed")
          process.send(runtime, WriterFailed)
        }
      }
    Error(_) -> {
      io.println_error("executor outbound message encoding failed")
      process.send(runtime, WriterFailed)
    }
  }
}

fn reader_loop(runtime: Subject(RuntimeMessage)) -> Nil {
  case read_frame(protocol.max_frame_body_len) {
    Ok(body) -> {
      process.send(runtime, ReaderFrame(body))
      reader_loop(runtime)
    }
    Error(_) -> process.send(runtime, ReaderClosed)
  }
}

fn health_loop(writer: Subject(ExecutorMessage), interval: Int) -> Nil {
  process.sleep(interval)
  send(writer, Health(HealthMessage(status: Healthy, message: "")))
  health_loop(writer, interval)
}

fn scanner_loop(runtime: Subject(RuntimeMessage), interval: Int) -> Nil {
  process.sleep(interval)
  process.send(runtime, ScanModules)
  scanner_loop(runtime, interval)
}

@external(erlang, "hot_reload_ffi", "prepare_stdio")
fn prepare_stdio() -> Result(Nil, String)

@external(erlang, "hot_reload_ffi", "plain_arguments")
fn plain_arguments() -> List(String)

@external(erlang, "hot_reload_ffi", "read_frame")
fn read_frame(max_body: Int) -> Result(BitArray, ReadError)

@external(erlang, "hot_reload_ffi", "write_frame")
fn write_frame(body: BitArray) -> Result(Nil, ReadError)

@external(erlang, "erlang", "halt")
fn exit_failure(status: Int) -> Nil
