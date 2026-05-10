import gleam/list
import verb/precondition

fn facts() -> precondition.Context {
  precondition.Context(
    services: ["web"],
    states: [#("/svc/web", "running")],
    online_nodes: ["node-a"],
  )
}

pub fn parse_when_all_predicates_are_available_evaluates_facts_test() {
  let assert Ok(expression) =
    precondition.parse(
      "service_exists(\"web\") && state_equals(\"/svc/web\", \"running\") && node_online(\"node-a\")",
    )
  assert precondition.evaluate(expression, facts())
}

pub fn parse_when_boolean_operators_are_combined_honors_precedence_test() {
  let assert Ok(expression) =
    precondition.parse(
      "!false && (service_exists(\"missing\") || state_equals(\"/svc/web\", \"running\"))",
    )
  assert precondition.evaluate(expression, facts())

  let assert Ok(disjunction) = precondition.parse("false || true && false")
  assert !precondition.evaluate(disjunction, facts())
}

pub fn evaluate_when_state_or_node_differs_returns_false_test() {
  let assert Ok(expression) =
    precondition.parse("state_equals(\"/svc/web\", \"stopped\")")
  assert !precondition.evaluate(expression, facts())

  let assert Ok(offline) = precondition.parse("node_online(\"node-b\")")
  assert !precondition.evaluate(offline, facts())
}

pub fn parse_when_input_requests_arbitrary_code_rejects_test() {
  let inputs = [
    "os.execute(\"true\")",
    "service_exists(\"web\"); node_online(\"node-a\")",
    "service_exists(\"web\") | true",
    "service_exists(web)",
    "service_exists(\"web\") trailing",
    "service_exists(\"unterminated)",
  ]
  assert list.all(inputs, fn(input) {
    case precondition.parse(input) {
      Error(precondition.ParseError(_)) -> True
      _ -> False
    }
  })
}
