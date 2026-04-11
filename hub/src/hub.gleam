import gleam/io
import ninep/server

const default_ninep_port = 5640

pub fn main() -> Nil {
  case port_from_env(default_ninep_port) {
    Error(message) -> io.println("error: " <> message)
    Ok(port) ->
      case server.run(port) {
        Ok(Nil) -> Nil
        Error(message) -> io.println("error: " <> message)
      }
  }
}

@external(erlang, "ninep_server_ffi", "port_from_env")
fn port_from_env(default: Int) -> Result(Int, String)
