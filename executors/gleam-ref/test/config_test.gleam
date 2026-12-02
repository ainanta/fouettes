import config
import gleam/list
import gleam/option.{None, Some}

pub fn config_when_arguments_are_complete_preserves_literal_values_test() {
  let assert Ok(parsed) =
    config.parse([
      "--executor", "gleam-test", "--verbs", "demo.echo,demo.late",
      "--hot-reload-dir", "/var/lib/fouettes/plugins", "--health-interval-ms",
      "100", "--reload-interval-ms", "50", "--invoke-delay-ms", "25",
    ])
  assert parsed.executor == "gleam-test"
  assert parsed.verbs == ["demo.echo", "demo.late"]
  assert parsed.hot_reload_directory == Some("/var/lib/fouettes/plugins")
  assert parsed.health_interval_ms == 100
  assert parsed.reload_interval_ms == 50
  assert parsed.invoke_delay_ms == 25
}

pub fn config_when_arguments_are_empty_uses_bounded_defaults_test() {
  let assert Ok(parsed) = config.parse([])
  assert parsed.executor == "gleam-ref"
  assert parsed.verbs == ["demo.echo", "demo.undo"]
  assert parsed.hot_reload_directory == None
  assert parsed.health_interval_ms > 0
  assert parsed.reload_interval_ms > 0
  assert parsed.invoke_delay_ms == 0
}

pub fn config_when_verbs_contain_duplicates_rejects_arguments_test() {
  assert config.parse(["--verbs", "demo.echo,demo.echo"])
    == Error("verb allowlist contains duplicates")
}

pub fn config_when_invoke_delay_is_outside_bounds_rejects_arguments_test() {
  list.each(["-1", "10001"], fn(value) {
    assert config.parse(["--invoke-delay-ms", value])
      == Error("invoke delay must be within 0..10000 milliseconds")
  })
}

pub fn config_when_invoke_delay_reaches_upper_bound_accepts_test() {
  let assert Ok(parsed) = config.parse(["--invoke-delay-ms", "10000"])
  assert parsed.invoke_delay_ms == 10_000
}

pub fn config_when_flag_is_unknown_rejects_arguments_test() {
  assert config.parse(["--unknown"])
    == Error("unknown or incomplete executor argument: --unknown")
}

pub fn config_when_sample_verbs_have_local_paths_accepts_them_test() {
  let assert Ok(parsed) =
    config.parse([
      "--verbs", "svc.deploy,db.write", "--sample-root", "/srv/sample",
      "--sample-runtime", "/opt/fouettes/sample_runtime.py", "--sample-server",
      "/opt/fouettes/web_server.py",
    ])
  assert parsed.sample_root == Some("/srv/sample")
  assert parsed.sample_runtime == Some("/opt/fouettes/sample_runtime.py")
  assert parsed.sample_server == Some("/opt/fouettes/web_server.py")
}

pub fn config_when_sample_paths_are_incomplete_rejects_arguments_test() {
  let assert Error(_) = config.parse(["--verbs", "svc.deploy"])
  let assert Error(_) = config.parse(["--sample-root", "/srv/sample"])
}
