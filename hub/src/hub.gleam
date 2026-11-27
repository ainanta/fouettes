import gleam/io
import gleam/result
import goal/planner
import goal/runtime as goal_runtime
import intent_transport/server as intent_server
import ninep/server
import security/tls
import store/connection
import store/migrate
import store/target_lock
import verb/agent_channel

const default_ninep_port = 5640

const default_intent_port = 5641

const default_database_path = "fouettes-hub.db"

pub fn main() -> Nil {
  case port_from_env(default_ninep_port) {
    Error(message) -> io.println("error: " <> message)
    Ok(port) ->
      case intent_port_from_env(default_intent_port) {
        Error(message) -> io.println("error: " <> message)
        Ok(intent_port) ->
          case database_path_from_env(default_database_path) {
            Error(message) -> io.println("error: " <> message)
            Ok(database_path) ->
              case tls.from_env() {
                Error(message) -> io.println("error: " <> message)
                Ok(tls_config) ->
                  case planner.load_from_env() {
                    Error(message) -> io.println("error: " <> message)
                    Ok(plans) ->
                      run_hub(
                        port,
                        intent_port,
                        database_path,
                        tls_config,
                        plans,
                      )
                  }
              }
          }
      }
  }
}

fn run_hub(
  port: Int,
  intent_port: Int,
  database_path: String,
  tls_config: tls.Config,
  plans: planner.Plans,
) -> Nil {
  case connection.open(database_path) {
    Error(_) -> io.println("error: could not open hub store")
    Ok(store) ->
      case migrate_store(store) {
        Error(message) -> {
          let _ = connection.close(store)
          io.println("error: " <> message)
        }
        Ok(Nil) -> {
          // NOTE: crash recovery reconciles lock rows with authoritative goal
          // states before serving; a failed reconciliation aborts startup.
          // 崩溃恢复在对外服务前对账锁表与权威 Goal 状态；对账失败则中止启动。
          case
            target_lock.reconcile(
              store:,
              occurred_at: goal_runtime.occurred_at(),
            )
          {
            Error(_) -> {
              let _ = connection.close(store)
              io.println("error: could not reconcile target locks")
            }
            Ok(_) -> {
              let manager = agent_channel.start()
              case
                intent_server.start(
                  intent_port,
                  store,
                  manager,
                  tls_config,
                  plans,
                )
              {
                Error(message) -> io.println("error: " <> message)
                Ok(running_intent) -> {
                  intent_server.announce(running_intent)
                  case
                    server.run(
                      port,
                      store,
                      agent_channel.sender(manager),
                      tls_config,
                    )
                  {
                    Ok(Nil) -> Nil
                    Error(message) -> io.println("error: " <> message)
                  }
                  intent_server.stop(running_intent)
                }
              }
              let _ = connection.close(store)
              Nil
            }
          }
        }
      }
  }
}

fn migrate_store(store: connection.Store) -> Result(Nil, String) {
  case priv_dir("hub") {
    Error(message) -> Error(message)
    Ok(dir) ->
      migrate.migrate(store:, migrations_dir: dir <> "/migrations")
      |> result.replace_error("could not migrate hub store")
  }
}

@external(erlang, "ninep_server_ffi", "port_from_env")
fn port_from_env(default: Int) -> Result(Int, String)

@external(erlang, "intent_server_ffi", "port_from_env")
fn intent_port_from_env(default: Int) -> Result(Int, String)

@external(erlang, "ninep_server_ffi", "database_path_from_env")
fn database_path_from_env(default: String) -> Result(String, String)

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)
