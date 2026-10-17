SELECT name, applies_to, request_schema, preconditions, inverse, timeout_ms, policy_default, idempotent
FROM verbs
WHERE instr(',' || node_classes || ',', ',' || ? || ',') > 0
ORDER BY name
