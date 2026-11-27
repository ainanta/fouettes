# Verb cards for "people"

## "db.write"

- verb: "db.write"
- applies_to: "svc"
- parameters: {"value":"text"}
- preconditions: "true"
- inverse: "quarantine-restore"
- timeout_ms: 30000
- policy_default: "rollback"
- idempotent: 0
- ttlMs: 30000
- cache: verb directory listings only; status and task results use ttlMs=0

## "svc.deploy"

- verb: "svc.deploy"
- applies_to: "svc"
- parameters: {"message":"text","port":"uint","version":"text"}
- preconditions: "true"
- inverse: "svc.rollback-deploy"
- timeout_ms: 30000
- policy_default: "rollback"
- idempotent: 1
- ttlMs: 30000
- cache: verb directory listings only; status and task results use ttlMs=0

## "svc.healthy"

- verb: "svc.healthy"
- applies_to: "svc"
- parameters: {}
- preconditions: "true"
- inverse: "svc.healthy"
- timeout_ms: 5000
- policy_default: "rollback"
- idempotent: 1
- ttlMs: 30000
- cache: verb directory listings only; status and task results use ttlMs=0

## "svc.rollback-deploy"

- verb: "svc.rollback-deploy"
- applies_to: "svc"
- parameters: {"message":"text","port":"uint","version":"text"}
- preconditions: "true"
- inverse: "svc.deploy"
- timeout_ms: 30000
- policy_default: "rollback"
- idempotent: 1
- ttlMs: 30000
- cache: verb directory listings only; status and task results use ttlMs=0

## "svc.start"

- verb: "svc.start"
- applies_to: "svc"
- parameters: {}
- preconditions: "true"
- inverse: "svc.stop"
- timeout_ms: 30000
- policy_default: "rollback"
- idempotent: 1
- ttlMs: 30000
- cache: verb directory listings only; status and task results use ttlMs=0

## "svc.stop"

- verb: "svc.stop"
- applies_to: "svc"
- parameters: {}
- preconditions: "true"
- inverse: "svc.start"
- timeout_ms: 30000
- policy_default: "rollback"
- idempotent: 1
- ttlMs: 30000
- cache: verb directory listings only; status and task results use ttlMs=0
