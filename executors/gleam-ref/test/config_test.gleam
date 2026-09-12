import config
import gleam/option.{None, Some}

pub fn config_when_arguments_are_complete_preserves_literal_values_test() {
  let assert Ok(parsed) =
    config.parse([
      "--executor", "gleam-test", "--verbs", "demo.echo,demo.late",
      "--hot-reload-dir", "/var/lib/fouettes/plugins", "--health-interval-ms",
      "100", "--reload-interval-ms", "50",
    ])
  assert parsed.executor == "gleam-test"
  assert parsed.verbs == ["demo.echo", "demo.late"]
  assert parsed.hot_reload_directory == Some("/var/lib/fouettes/plugins")
  assert parsed.health_interval_ms == 100
  assert parsed.reload_interval_ms == 50
}

pub fn config_when_arguments_are_empty_uses_bounded_defaults_test() {
  let assert Ok(parsed) = config.parse([])
  assert parsed.executor == "gleam-ref"
  assert parsed.verbs == ["demo.echo", "demo.undo"]
  assert parsed.hot_reload_directory == None
  assert parsed.health_interval_ms > 0
  assert parsed.reload_interval_ms > 0
}

pub fn config_when_verbs_contain_duplicates_rejects_arguments_test() {
  assert config.parse(["--verbs", "demo.echo,demo.echo"])
    == Error("verb allowlist contains duplicates")
}

pub fn config_when_flag_is_unknown_rejects_arguments_test() {
  assert config.parse(["--unknown"])
    == Error("unknown or incomplete executor argument: --unknown")
}
