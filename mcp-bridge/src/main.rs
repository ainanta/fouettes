use fouettes_config::load_bridge_from_env;
use fouettes_mcp_bridge::serve_stdio;

fn main() {
    if let Err(message) = run() {
        eprintln!("error: {message}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), String> {
    let config = load_bridge_from_env().map_err(|error| error.to_string())?;
    serve_stdio(config)
}
