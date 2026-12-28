//// Runtime probe verification and reverse-order rollback orchestration.
//// 运行时 probe 验证与严格逆序回滚编排。

import cbor_gleam as cbor
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import goal/budget
import goal/compensation
import goal/engine
import goal/planner
import goal/probe
import goal/runtime as goal_runtime
import goal/success_spec
import intent
import namespace/projection
import sqlight.{type Connection}
import store/approval as approval_store
import store/budget as budget_store
import store/connection.{type Store}
import store/goal as goal_store
import store/journal
import store/node_identity
import store/orchestration as orchestration_store
import store/plan as plan_store
import store/registry
import store/response as response_store
import verb/agent_channel
import verb/pipeline
import verb/runtime

const internal_actor = "hub-goal-engine"

/// Summary: replaceable clock, entropy, fencing and transport boundaries.
/// 可替换的时钟、熵源、fencing 与传输边界。
pub type Dependencies {
  Dependencies(
    metadata: runtime.ApprovalSource,
    fencing_token: node_identity.TokenSource,
    sender: agent_channel.Sender,
    occurred_at: fn() -> String,
    plans: planner.Plans,
  )
}

/// Summary: orchestration, persistence and ordinary pipeline failures.
/// 编排、持久化与普通管道失败。
pub type OrchestrationError {
  SqlError(error: sqlight.Error)
  GoalFailed(error: goal_store.GoalError)
  BudgetFailed(error: budget_store.BudgetError)
  RegistryFailed(error: registry.LookupError)
  PipelineFailed(error: pipeline.PipelineError)
  IntentFailed(error: intent.IntentError)
  EngineFailed(error: engine.EngineError)
  InvalidSuccessSpec
  InvalidState(reason: String)
  ActionsIncomplete
  UnsafeCompensation(reason: String)
  SendFailed(error: agent_channel.SendError)
}

type Progress {
  Complete
  Waiting
}

/// Summary: builds production dependencies with injected infrastructure implementations.
/// 使用注入的基础设施实现构造生产依赖。
pub fn dependencies(
  sender: agent_channel.Sender,
  plans: planner.Plans,
) -> Dependencies {
  Dependencies(
    metadata: runtime.approval_metadata,
    fencing_token: node_identity.next_fencing_token,
    sender:,
    occurred_at: goal_runtime.occurred_at,
    plans:,
  )
}

/// Summary: dispatches one ordinary goal action and durably records its inverse arguments.
/// 派发一个普通 Goal 动作并持久记录其逆操作参数。
/// Invariants: inverse validation, target locking, budget reservation and journaling share
/// the ordinary pipeline; channel acceptance is not execution success.
/// 不变量：逆操作校验、目标锁、预算预扣与 journal 均沿用普通管道；通道受理不代表执行成功。
pub fn dispatch_action(
  store: Store,
  services: projection.ServiceSource,
  goal_id: String,
  path: String,
  body: BitArray,
  inverse_args: BitArray,
  now: Int,
  dependencies: Dependencies,
) -> Result(pipeline.Accepted, OrchestrationError) {
  use deadline_at <- result.try(goal_deadline(store, goal_id))
  let context = goal_context(dependencies, goal_id, deadline_at)
  let writer = fn(store, entry: journal.Entry) {
    case compensation.validate_inverse_template(entry.intent, inverse_args) {
      Ok(_) -> orchestration_store.append_action(store, entry, inverse_args)
      Error(_) ->
        Error(journal.SqlError(invalid_data("invalid inverse declaration")))
    }
  }
  pipeline.execute_internal(
    store:,
    services:,
    path:,
    body:,
    actor: internal_actor,
    goal_id:,
    dependencies: pipeline_dependencies(
      dependencies,
      context,
      writer,
      dispatch_sender(store, dependencies, now),
    ),
  )
  |> result.map_error(PipelineFailed)
}

/// Summary: marks the successful action plan complete and starts or finishes verification.
/// 将成功动作计划标记为完成，并开始验证或直接完结。
/// Errors: rejects missing, failed, uncertain or still-running actions instead of probing early.
/// 动作缺失、失败、不确定或仍在运行时拒绝提前探活。
pub fn complete_actions(
  store: Store,
  goal_id: String,
  now: Int,
  occurred_at: String,
) -> Result(Nil, OrchestrationError) {
  use goal <- result.try(load_goal(store, goal_id, now))
  use spec <- result.try(decode_spec(goal))
  use state <- result.try(load_state(store, goal_id))
  use _ <- result.try(case state.phase {
    orchestration_store.Actions -> Ok(Nil)
    _ -> Error(InvalidState(reason: "actions are already complete"))
  })
  use actions <- result.try(
    orchestration_store.list_work(store, goal_id, orchestration_store.Action)
    |> result.map_error(SqlError),
  )
  use _ <- result.try(require_actions_succeeded(store, actions))
  case spec.criteria {
    [] -> finish(store, state, "success", "actions_completed", occurred_at, now)
    _ -> {
      let next =
        orchestration_store.State(
          ..state,
          phase: orchestration_store.Verifying,
          probe_index: 0,
          window_started_at: Some(now),
          next_probe_at: Some(now),
        )
      transition(store, next, "verifying", occurred_at, now)
    }
  }
}

/// Summary: advances every unfinished orchestrated goal in stable goal order.
/// 按稳定 Goal 顺序推进全部未完结编排。
pub fn advance_all(
  store: Store,
  services: projection.ServiceSource,
  now: Int,
  occurred_at: String,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  use goal_ids <- result.try(
    orchestration_store.list_active_goal_ids(store)
    |> result.map_error(SqlError),
  )
  list.try_fold(goal_ids, Nil, fn(_, goal_id) {
    advance(store, services, goal_id, now, occurred_at, dependencies)
  })
}

/// Summary: advances one goal from durable responses and an injected clock.
/// 根据持久响应与注入时钟推进一个 Goal。
/// Invariants: uncertainty always wins; waiting approval and in-flight work never dispatch
/// a parallel inverse. 不变量：uncertain 永远优先；等待批准与在途工作绝不并行派发逆操作。
pub fn advance(
  store: Store,
  services: projection.ServiceSource,
  goal_id: String,
  now: Int,
  occurred_at: String,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  use goal <- result.try(load_goal(store, goal_id, now))
  use state_option <- result.try(
    orchestration_store.get_state(store, goal_id) |> result.map_error(SqlError),
  )
  case state_option {
    None ->
      case goal.finished_at, planner.is_configured(dependencies.plans) {
        Some(_), _ | _, False -> Ok(Nil)
        None, True ->
          start_plan(store, services, goal, now, occurred_at, dependencies)
      }
    Some(state) ->
      case goal.finished_at {
        Some(_) ->
          case state.phase {
            orchestration_store.Finished -> Ok(Nil)
            _ -> {
              let finished =
                orchestration_store.State(
                  ..state,
                  phase: orchestration_store.Finished,
                  window_started_at: None,
                  next_probe_at: None,
                )
              run(store, fn() {
                orchestration_store.set_state_in_transaction(
                  store,
                  finished,
                  now,
                )
                |> result.map_error(SqlError)
              })
            }
          }
        None -> {
          use allowed <- result.try(
            response_store.is_automatic_compensation_allowed(store:, goal_id:)
            |> result.map_error(SqlError),
          )
          case allowed {
            False ->
              finish(
                store,
                state,
                "failed-unresolved",
                "uncertain",
                occurred_at,
                now,
              )
            True -> {
              use _ <- result.try(case goal.status {
                "compensation-required" -> Ok(Nil)
                _ -> resend_pending(store, state, now, dependencies)
              })
              case goal.status, state.phase {
                "compensation-required", _ ->
                  begin_rollback(
                    store,
                    services,
                    goal,
                    state,
                    now,
                    occurred_at,
                    dependencies,
                  )
                _, orchestration_store.Actions ->
                  advance_actions(
                    store,
                    services,
                    goal,
                    state,
                    now,
                    occurred_at,
                    dependencies,
                  )
                _, orchestration_store.Verifying ->
                  advance_verifying(
                    store,
                    services,
                    goal,
                    state,
                    now,
                    occurred_at,
                    dependencies,
                  )
                _, orchestration_store.Compensating ->
                  advance_compensating(
                    store,
                    services,
                    goal,
                    state,
                    now,
                    occurred_at,
                    dependencies,
                  )
                _, _ -> Ok(Nil)
              }
            }
          }
        }
      }
  }
}

type ActionProgress {
  ActionsReady
  ActionsFailed
  ActionsWaiting
}

fn start_plan(
  store: Store,
  services: projection.ServiceSource,
  goal: goal_store.GoalState,
  now: Int,
  occurred_at: String,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  let state =
    orchestration_store.State(
      goal_id: goal.id,
      phase: orchestration_store.Actions,
      probe_index: 0,
      window_started_at: None,
      next_probe_at: None,
    )
  case goal.status {
    "compensation-required" -> {
      use _ <- result.try(
        plan_store.initialize(store, goal.id, [], now)
        |> result.map_error(SqlError),
      )
      begin_rollback(
        store,
        services,
        goal,
        state,
        now,
        occurred_at,
        dependencies,
      )
    }
    "accepted" ->
      case
        planner.actions(dependencies.plans, goal.goal_kind, goal.target_service)
      {
        Ok(actions) -> {
          use _ <- result.try(
            plan_store.initialize(store, goal.id, actions, now)
            |> result.map_error(SqlError),
          )
          advance_actions(
            store,
            services,
            goal,
            state,
            now,
            occurred_at,
            dependencies,
          )
        }
        Error(Nil) -> {
          use _ <- result.try(
            plan_store.initialize(store, goal.id, [], now)
            |> result.map_error(SqlError),
          )
          finish(
            store,
            state,
            "failed-unresolved",
            "plan_unavailable",
            occurred_at,
            now,
          )
        }
      }
    _ -> {
      use _ <- result.try(
        plan_store.initialize(store, goal.id, [], now)
        |> result.map_error(SqlError),
      )
      finish(
        store,
        state,
        "failed-unresolved",
        "invalid_plan_state",
        occurred_at,
        now,
      )
    }
  }
}

fn advance_actions(
  store: Store,
  services: projection.ServiceSource,
  goal: goal_store.GoalState,
  state: orchestration_store.State,
  now: Int,
  occurred_at: String,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  use work <- result.try(
    orchestration_store.list_work(store, goal.id, orchestration_store.Action)
    |> result.map_error(SqlError),
  )
  use progress <- result.try(inspect_actions(store, work))
  case progress {
    ActionsFailed ->
      begin_rollback(
        store,
        services,
        goal,
        state,
        now,
        occurred_at,
        dependencies,
      )
    ActionsWaiting -> Ok(Nil)
    ActionsReady -> {
      use plan <- result.try(
        plan_store.list_actions(store, goal.id) |> result.map_error(SqlError),
      )
      case list.length(work) > list.length(plan) {
        True ->
          Error(InvalidState(reason: "goal work exceeds its durable plan"))
        False ->
          case list.drop(plan, list.length(work)) {
            [next, ..] ->
              case
                dispatch_action(
                  store,
                  services,
                  goal.id,
                  "/svc/" <> goal.target_service <> "/ctl/" <> next.verb,
                  next.args,
                  next.inverse_args,
                  now,
                  dependencies,
                )
              {
                Ok(_) -> Ok(Nil)
                Error(PipelineFailed(_)) ->
                  begin_rollback(
                    store,
                    services,
                    goal,
                    state,
                    now,
                    occurred_at,
                    dependencies,
                  )
                Error(error) -> Error(error)
              }
            [] -> complete_actions(store, goal.id, now, occurred_at)
          }
      }
    }
  }
}

fn inspect_actions(
  store: Store,
  work: List(orchestration_store.Work),
) -> Result(ActionProgress, OrchestrationError) {
  case work {
    [] -> Ok(ActionsReady)
    [action, ..rest] -> {
      use terminal <- result.try(
        orchestration_store.terminal(store, action.intent_id)
        |> result.map_error(SqlError),
      )
      case action.dispatch_status, terminal {
        orchestration_store.Failed, _ -> Ok(ActionsFailed)
        _, Some(orchestration_store.Terminal(status: "result", ..)) ->
          inspect_actions(store, rest)
        _, Some(orchestration_store.Terminal(status: "failure", ..)) ->
          Ok(ActionsFailed)
        _, Some(orchestration_store.Terminal(status: "uncertain", ..)) ->
          Ok(ActionsFailed)
        _, _ -> Ok(ActionsWaiting)
      }
    }
  }
}

fn resend_pending(
  store: Store,
  state: orchestration_store.State,
  now: Int,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  let role = case state.phase {
    orchestration_store.Actions -> orchestration_store.Action
    orchestration_store.Verifying -> orchestration_store.Probe
    orchestration_store.Compensating -> orchestration_store.Compensation
    orchestration_store.Finished -> orchestration_store.Action
  }
  use work <- result.try(case state.phase {
    orchestration_store.Finished -> Ok([])
    _ ->
      orchestration_store.list_work(store, state.goal_id, role)
      |> result.map_error(SqlError)
  })
  list.try_fold(work, Nil, fn(_, item) {
    case item.dispatch_status {
      orchestration_store.Pending -> {
        use work_order <- result.try(
          intent.decode(item.encoded_intent) |> result.map_error(IntentFailed),
        )
        use node_name <- result.try(target_node(work_order.target))
        case
          dispatch_sender(store, dependencies, now)(
            node_name,
            item.encoded_intent,
          )
        {
          Ok(Nil) -> Ok(Nil)
          Error(_) ->
            budget_store.settle(
              store,
              work_order.intent_id,
              work_order.goal_id,
              budget.DispatchFailed,
              now,
            )
            |> result.map_error(BudgetFailed)
            |> result.replace(Nil)
        }
      }
      _ -> Ok(Nil)
    }
  })
}

fn advance_verifying(
  store: Store,
  services: projection.ServiceSource,
  goal: goal_store.GoalState,
  state: orchestration_store.State,
  now: Int,
  occurred_at: String,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  use spec <- result.try(decode_spec(goal))
  case success_spec.criterion_at(spec, state.probe_index) {
    None -> finish(store, state, "success", "probes_passed", occurred_at, now)
    Some(criterion) -> {
      use attempts <- result.try(
        orchestration_store.list_probes(store, goal.id, state.probe_index)
        |> result.map_error(SqlError),
      )
      use observation <- result.try(probe_observation(store, attempts))
      case state.window_started_at, state.next_probe_at {
        Some(started_at), Some(next_probe_at) ->
          case
            probe.decide(
              criterion.duration_ms,
              started_at,
              next_probe_at,
              observation,
              now,
            )
          {
            probe.ProbeFailed ->
              begin_rollback(
                store,
                services,
                goal,
                state,
                now,
                occurred_at,
                dependencies,
              )
            probe.Wait -> Ok(Nil)
            probe.DispatchProbe ->
              dispatch_probe(
                store,
                services,
                goal,
                state,
                criterion,
                now,
                dependencies,
              )
            probe.CriterionPassed ->
              pass_criterion(
                store,
                services,
                goal,
                state,
                spec,
                now,
                occurred_at,
                dependencies,
              )
          }
        _, _ -> Error(InvalidState(reason: "verifying cursor is incomplete"))
      }
    }
  }
}

fn pass_criterion(
  store: Store,
  services: projection.ServiceSource,
  goal: goal_store.GoalState,
  state: orchestration_store.State,
  spec: success_spec.SuccessSpec,
  now: Int,
  occurred_at: String,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  let next_index = state.probe_index + 1
  case success_spec.criterion_at(spec, next_index) {
    None -> finish(store, state, "success", "probes_passed", occurred_at, now)
    Some(_) -> {
      let next =
        orchestration_store.State(
          ..state,
          probe_index: next_index,
          window_started_at: Some(now),
          next_probe_at: Some(now),
        )
      use _ <- result.try(transition(store, next, "verifying", occurred_at, now))
      advance_verifying(
        store,
        services,
        goal,
        next,
        now,
        occurred_at,
        dependencies,
      )
    }
  }
}

fn dispatch_probe(
  store: Store,
  services: projection.ServiceSource,
  goal: goal_store.GoalState,
  state: orchestration_store.State,
  criterion: success_spec.Criterion,
  now: Int,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  use path <- result.try(
    success_spec.probe_path(criterion, goal.target_service)
    |> result.replace_error(InvalidSuccessSpec),
  )
  use deadline_at <- result.try(goal_deadline(store, goal.id))
  let context = goal_context(dependencies, goal.id, deadline_at)
  let writer = fn(store, entry: journal.Entry) {
    orchestration_store.append_probe(
      store,
      entry,
      state.probe_index,
      entry.accepted_at + probe.interval_ms,
    )
  }
  case
    pipeline.execute_internal(
      store:,
      services:,
      path:,
      body: cbor.encode(cbor.Map([])),
      actor: internal_actor,
      goal_id: goal.id,
      dependencies: pipeline_dependencies(
        dependencies,
        context,
        writer,
        dispatch_sender(store, dependencies, now),
      ),
    )
  {
    Ok(_) -> Ok(Nil)
    Error(pipeline.BudgetExceeded(_)) -> {
      use current <- result.try(load_goal(store, goal.id, now))
      begin_rollback(
        store,
        services,
        current,
        state,
        now,
        dependencies.occurred_at(),
        dependencies,
      )
    }
    Error(error) -> Error(PipelineFailed(error))
  }
}

fn begin_rollback(
  store: Store,
  services: projection.ServiceSource,
  goal: goal_store.GoalState,
  state: orchestration_store.State,
  now: Int,
  occurred_at: String,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  use allowed <- result.try(
    response_store.is_automatic_compensation_allowed(store:, goal_id: goal.id)
    |> result.map_error(SqlError),
  )
  case allowed {
    False ->
      finish(store, state, "failed-unresolved", "uncertain", occurred_at, now)
    True -> {
      use spec <- result.try(decode_spec(goal))
      use policies <- result.try(relevant_policies(store, goal.id))
      case compensation.effective_rollback(spec.rollback_requested, policies) {
        False ->
          finish(
            store,
            state,
            "failed-unresolved",
            "rollback_disabled",
            occurred_at,
            now,
          )
        True -> {
          let next =
            orchestration_store.State(
              ..state,
              phase: orchestration_store.Compensating,
              window_started_at: None,
              next_probe_at: None,
            )
          use _ <- result.try(transition(
            store,
            next,
            "compensating",
            occurred_at,
            now,
          ))
          advance_compensating(
            store,
            services,
            goal,
            next,
            now,
            occurred_at,
            dependencies,
          )
        }
      }
    }
  }
}

fn advance_compensating(
  store: Store,
  services: projection.ServiceSource,
  goal: goal_store.GoalState,
  state: orchestration_store.State,
  now: Int,
  occurred_at: String,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  use gate <- result.try(
    approval_store.get(store, goal.id) |> result.map_error(SqlError),
  )
  case gate {
    Some(approval_store.Gate(status: approval_store.AwaitingApproval, ..)) ->
      Ok(Nil)
    Some(approval_store.Gate(status: approval_store.FailedUnresolved, ..)) ->
      finish(
        store,
        state,
        "failed-unresolved",
        "approval_unresolved",
        occurred_at,
        now,
      )
    _ -> {
      use actions <- result.try(successful_actions(store, goal.id))
      let reversed = list.reverse(actions)
      use progress <- result.try(advance_inverse_actions(
        store,
        services,
        goal,
        state,
        reversed,
        now,
        occurred_at,
        dependencies,
      ))
      case progress {
        Complete ->
          finish(
            store,
            state,
            "failed-rolled-back",
            "compensation_completed",
            occurred_at,
            now,
          )
        Waiting -> Ok(Nil)
      }
    }
  }
}

fn advance_inverse_actions(
  store: Store,
  services: projection.ServiceSource,
  goal: goal_store.GoalState,
  state: orchestration_store.State,
  actions: List(orchestration_store.Work),
  now: Int,
  occurred_at: String,
  dependencies: Dependencies,
) -> Result(Progress, OrchestrationError) {
  case actions {
    [] -> Ok(Complete)
    [action, ..rest] -> {
      use attempts <- result.try(
        orchestration_store.list_compensation(store, action.intent_id)
        |> result.map_error(SqlError),
      )
      case list.last(attempts) {
        Error(Nil) -> {
          case
            dispatch_compensation(
              store,
              services,
              goal,
              action,
              now,
              dependencies,
            )
          {
            Ok(Nil) -> Ok(Waiting)
            Error(UnsafeCompensation(reason)) ->
              finish(
                store,
                state,
                "failed-unresolved",
                reason,
                occurred_at,
                now,
              )
              |> result.replace(Waiting)
            Error(PipelineFailed(pipeline.ArgumentsRejected(_))) ->
              finish(
                store,
                state,
                "failed-unresolved",
                "inverse_arguments_rejected",
                occurred_at,
                now,
              )
              |> result.replace(Waiting)
            Error(error) -> Error(error)
          }
        }
        Ok(latest) -> {
          use terminal <- result.try(
            orchestration_store.terminal(store, latest.intent_id)
            |> result.map_error(SqlError),
          )
          case latest.dispatch_status, terminal {
            orchestration_store.Failed, _ ->
              finish(
                store,
                state,
                "failed-unresolved",
                "compensation_dispatch_failed",
                occurred_at,
                now,
              )
              |> result.replace(Waiting)
            _, Some(orchestration_store.Terminal(status: "result", ..)) ->
              advance_inverse_actions(
                store,
                services,
                goal,
                state,
                rest,
                now,
                occurred_at,
                dependencies,
              )
            _, Some(orchestration_store.Terminal(status: "uncertain", ..)) ->
              finish(
                store,
                state,
                "failed-unresolved",
                "uncertain",
                occurred_at,
                now,
              )
              |> result.replace(Waiting)
            _,
              Some(orchestration_store.Terminal(
                status: "failure",
                reason: Some(reason),
              ))
            ->
              case string.starts_with(reason, "human_approval_required:") {
                True -> Ok(Waiting)
                False ->
                  finish(
                    store,
                    state,
                    "failed-unresolved",
                    "compensation_failed",
                    occurred_at,
                    now,
                  )
                  |> result.replace(Waiting)
              }
            _, Some(_) -> Ok(Waiting)
            _, None -> Ok(Waiting)
          }
        }
      }
    }
  }
}

fn dispatch_compensation(
  store: Store,
  services: projection.ServiceSource,
  goal: goal_store.GoalState,
  action: orchestration_store.Work,
  now: Int,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  use original <- result.try(
    intent.decode(action.encoded_intent) |> result.map_error(IntentFailed),
  )
  use inverse_args <- result.try(option.to_result(
    action.inverse_args,
    InvalidState(reason: "action has no inverse args"),
  ))
  use plan <- result.try(
    compensation.inverse_plan(original, inverse_args)
    |> result.map_error(fn(_) {
      UnsafeCompensation(reason: "invalid inverse declaration")
    }),
  )
  case plan.kind {
    compensation.RegisteredInverse -> {
      use registered <- result.try(
        registry.lookup(store:, name: plan.name)
        |> result.map_error(RegistryFailed),
      )
      case registered.touches_data {
        0 ->
          dispatch_registered_inverse(
            store,
            services,
            goal,
            original,
            action,
            plan,
            now,
            dependencies,
          )
        _ ->
          Error(UnsafeCompensation(reason: "registered inverse touches data"))
      }
    }
    _ ->
      dispatch_builtin_inverse(store, goal, original, plan, now, dependencies)
  }
}

fn dispatch_registered_inverse(
  store: Store,
  services: projection.ServiceSource,
  goal: goal_store.GoalState,
  original: intent.Intent,
  action: orchestration_store.Work,
  plan: compensation.InversePlan,
  now: Int,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  let path = original.target <> "/ctl/" <> plan.name
  use deadline <- result.try(goal_deadline(store, goal.id))
  let context = fn(_registered, _target) {
    let metadata = dependencies.metadata()
    runtime.IntentContext(
      intent_id: metadata.intent_id,
      goal_id: goal.id,
      idempotency_key: metadata.idempotency_key,
      accepted_at: metadata.accepted_at,
      deadline:,
      saga: intent.Saga(step: original.saga.step, compensation: [original.verb]),
    )
  }
  let writer = fn(store, entry: journal.Entry) {
    orchestration_store.append_compensation(store, entry, action.intent_id)
  }
  case
    pipeline.execute_internal(
      store:,
      services:,
      path:,
      body: plan.args,
      actor: internal_actor,
      goal_id: goal.id,
      dependencies: pipeline_dependencies(
        dependencies,
        context,
        writer,
        dispatch_sender(store, dependencies, now),
      ),
    )
  {
    Ok(_) -> Ok(Nil)
    Error(pipeline.BudgetExceeded(_)) ->
      finish_compensation_budget(
        store,
        goal.id,
        now,
        dependencies.occurred_at(),
      )
    Error(error) -> Error(PipelineFailed(error))
  }
}

fn dispatch_builtin_inverse(
  store: Store,
  goal: goal_store.GoalState,
  original: intent.Intent,
  plan: compensation.InversePlan,
  now: Int,
  dependencies: Dependencies,
) -> Result(Nil, OrchestrationError) {
  use node_name <- result.try(target_node(original.target))
  use deadline <- result.try(goal_deadline(store, goal.id))
  let metadata = dependencies.metadata()
  use fencing_token <- result.try(
    dependencies.fencing_token(store, node_name, metadata.accepted_at)
    |> result.map_error(fn(_) {
      InvalidState(reason: "fencing allocation failed")
    }),
  )
  let work_order =
    intent.Intent(
      intent_id: metadata.intent_id,
      goal_id: goal.id,
      fencing_token:,
      idempotency_key: metadata.idempotency_key,
      idempotent: True,
      touches_data: False,
      verb: plan.name,
      target: original.target,
      args: plan.args,
      deadline:,
      saga: intent.Saga(step: original.saga.step, compensation: [original.verb]),
    )
  let entry =
    journal.Entry(
      actor: internal_actor,
      actor_fingerprint: internal_actor,
      path: original.target <> "/ctl/" <> plan.name,
      before_image: cbor.encode(cbor.Map([])),
      intent: work_order,
      accepted_at: metadata.accepted_at,
      occurred_at: metadata.occurred_at,
    )
  case
    orchestration_store.append_compensation(store, entry, original.intent_id)
  {
    Ok(Nil) -> {
      use encoded <- result.try(
        intent.encode(work_order) |> result.map_error(IntentFailed),
      )
      case dispatch_sender(store, dependencies, now)(node_name, encoded) {
        Ok(Nil) -> Ok(Nil)
        Error(send_error) -> {
          use _ <- result.try(
            budget_store.settle(
              store,
              work_order.intent_id,
              goal.id,
              budget.DispatchFailed,
              now,
            )
            |> result.map_error(BudgetFailed),
          )
          Error(SendFailed(error: send_error))
        }
      }
    }
    Error(journal.BudgetFailed(budget_store.LimitExceeded(dimension))) -> {
      use _ <- result.try(
        engine.intervene(
          store,
          goal.id,
          dimension,
          internal_actor,
          metadata.occurred_at,
          now,
        )
        |> result.map_error(EngineFailed),
      )
      finish_compensation_budget(store, goal.id, now, metadata.occurred_at)
    }
    Error(error) -> Error(InvalidState(reason: journal_error_reason(error)))
  }
}

fn finish_compensation_budget(
  store: Store,
  goal_id: String,
  now: Int,
  occurred_at: String,
) -> Result(Nil, OrchestrationError) {
  use goal <- result.try(load_goal(store, goal_id, now))
  case goal.finished_at {
    Some(_) -> Ok(Nil)
    None -> {
      use state <- result.try(load_state(store, goal_id))
      finish(
        store,
        state,
        "failed-unresolved",
        "compensation_budget_exceeded",
        occurred_at,
        now,
      )
    }
  }
}

fn successful_actions(
  store: Store,
  goal_id: String,
) -> Result(List(orchestration_store.Work), OrchestrationError) {
  use actions <- result.try(
    orchestration_store.list_work(store, goal_id, orchestration_store.Action)
    |> result.map_error(SqlError),
  )
  use successful <- result.try(
    list.try_fold(actions, [], fn(acc, action) {
      use terminal <- result.try(
        orchestration_store.terminal(store, action.intent_id)
        |> result.map_error(SqlError),
      )
      case terminal {
        Some(orchestration_store.Terminal(status: "result", ..)) ->
          Ok([action, ..acc])
        _ -> Ok(acc)
      }
    }),
  )
  Ok(list.reverse(successful))
}

fn require_actions_succeeded(
  store: Store,
  actions: List(orchestration_store.Work),
) -> Result(Nil, OrchestrationError) {
  list.try_fold(actions, Nil, fn(_, action) {
    use terminal <- result.try(
      orchestration_store.terminal(store, action.intent_id)
      |> result.map_error(SqlError),
    )
    case action.dispatch_status, terminal {
      orchestration_store.Sent,
        Some(orchestration_store.Terminal(status: "result", ..))
      -> Ok(Nil)
      _, _ -> Error(ActionsIncomplete)
    }
  })
}

fn probe_observation(
  store: Store,
  attempts: List(orchestration_store.Work),
) -> Result(probe.Observation, OrchestrationError) {
  list.try_fold(
    attempts,
    probe.Observation(
      has_in_flight: False,
      has_failure: False,
      has_success: False,
    ),
    fn(observation, attempt) {
      use terminal <- result.try(
        orchestration_store.terminal(store, attempt.intent_id)
        |> result.map_error(SqlError),
      )
      let has_failure = case attempt.dispatch_status, terminal {
        orchestration_store.Failed, _ -> True
        _, Some(orchestration_store.Terminal(status: "failure", ..)) -> True
        _, Some(orchestration_store.Terminal(status: "uncertain", ..)) -> True
        _, _ -> observation.has_failure
      }
      let has_in_flight = case terminal {
        None if attempt.dispatch_status != orchestration_store.Failed -> True
        _ -> observation.has_in_flight
      }
      let has_success = case terminal {
        Some(orchestration_store.Terminal(status: "result", ..)) -> True
        _ -> observation.has_success
      }
      Ok(probe.Observation(
        has_in_flight: has_in_flight || observation.has_in_flight,
        has_failure: has_failure || observation.has_failure,
        has_success: has_success || observation.has_success,
      ))
    },
  )
}

fn relevant_policies(
  store: Store,
  goal_id: String,
) -> Result(List(String), OrchestrationError) {
  use actions <- result.try(
    orchestration_store.list_work(store, goal_id, orchestration_store.Action)
    |> result.map_error(SqlError),
  )
  use probes <- result.try(
    orchestration_store.list_work(store, goal_id, orchestration_store.Probe)
    |> result.map_error(SqlError),
  )
  list.try_map(list.append(actions, probes), fn(work) {
    use work_order <- result.try(
      intent.decode(work.encoded_intent) |> result.map_error(IntentFailed),
    )
    registry.lookup(store:, name: work_order.verb)
    |> result.map(fn(registered) { registered.policy_default })
    |> result.map_error(RegistryFailed)
  })
}

fn goal_context(
  dependencies: Dependencies,
  goal_id: String,
  deadline_at: Int,
) -> runtime.Source {
  fn(registered: registry.Verb, _target: String) {
    let metadata = dependencies.metadata()
    runtime.IntentContext(
      intent_id: metadata.intent_id,
      goal_id:,
      idempotency_key: metadata.idempotency_key,
      accepted_at: metadata.accepted_at,
      deadline: int_min(
        metadata.accepted_at + registered.timeout_ms,
        deadline_at,
      ),
      saga: intent.Saga(step: 0, compensation: [registered.inverse]),
    )
  }
}

fn pipeline_dependencies(
  dependencies: Dependencies,
  context: runtime.Source,
  writer: journal.Writer,
  sender: agent_channel.Sender,
) -> pipeline.Dependencies {
  pipeline.Dependencies(
    ..pipeline.default_dependencies(),
    context:,
    fencing_token: dependencies.fencing_token,
    journal: writer,
    sender:,
    occurred_at: dependencies.occurred_at,
  )
}

fn dispatch_sender(
  store: Store,
  dependencies: Dependencies,
  now: Int,
) -> agent_channel.Sender {
  fn(node_name, encoded) {
    let outcome = dependencies.sender(node_name, encoded)
    case intent.decode(encoded) {
      Ok(work_order) -> {
        let status = case outcome {
          Ok(Nil) -> orchestration_store.Sent
          Error(_) -> orchestration_store.Failed
        }
        let _ =
          orchestration_store.mark_dispatch(
            store,
            work_order.intent_id,
            status,
            now,
          )
        Nil
      }
      Error(_) -> Nil
    }
    outcome
  }
}

fn transition(
  store: Store,
  state: orchestration_store.State,
  status: String,
  occurred_at: String,
  now: Int,
) -> Result(Nil, OrchestrationError) {
  run(store, fn() {
    use _ <- result.try(
      goal_store.transition_in_transaction(
        store:,
        goal_id: state.goal_id,
        status:,
        actor: internal_actor,
        occurred_at:,
        changed_at: now,
      )
      |> result.map_error(GoalFailed),
    )
    orchestration_store.set_state_in_transaction(store, state, now)
    |> result.map_error(SqlError)
  })
}

fn finish(
  store: Store,
  state: orchestration_store.State,
  status: String,
  reason: String,
  occurred_at: String,
  now: Int,
) -> Result(Nil, OrchestrationError) {
  run(store, fn() {
    use _ <- result.try(case status {
      "failed-unresolved" ->
        approval_store.fail_unresolved_in_transaction(store, state.goal_id, now)
        |> result.map_error(SqlError)
        |> result.replace(Nil)
      _ -> Ok(Nil)
    })
    let result_bytes =
      cbor.encode(
        cbor.Map([
          #(cbor.Text("reason"), cbor.Text(reason)),
          #(cbor.Text("state"), cbor.Text(status)),
        ]),
      )
    use _ <- result.try(
      goal_store.complete_in_transaction(
        store:,
        goal_id: state.goal_id,
        status:,
        result_bytes:,
        actor: internal_actor,
        occurred_at:,
        finished_at: now,
      )
      |> result.map_error(GoalFailed),
    )
    let finished =
      orchestration_store.State(
        ..state,
        phase: orchestration_store.Finished,
        window_started_at: None,
        next_probe_at: None,
      )
    orchestration_store.set_state_in_transaction(store, finished, now)
    |> result.map_error(SqlError)
  })
}

fn load_goal(
  store: Store,
  goal_id: String,
  now: Int,
) -> Result(goal_store.GoalState, OrchestrationError) {
  use goal <- result.try(
    goal_store.get_hot(store:, goal_id:, now:) |> result.map_error(SqlError),
  )
  option.to_result(
    goal,
    InvalidState(reason: "goal is absent from the hot view"),
  )
}

fn load_state(
  store: Store,
  goal_id: String,
) -> Result(orchestration_store.State, OrchestrationError) {
  use state <- result.try(
    orchestration_store.get_state(store, goal_id) |> result.map_error(SqlError),
  )
  option.to_result(
    state,
    InvalidState(reason: "goal has no orchestration state"),
  )
}

fn decode_spec(
  goal: goal_store.GoalState,
) -> Result(success_spec.SuccessSpec, OrchestrationError) {
  success_spec.decode(goal.manifest_cbor)
  |> result.replace_error(InvalidSuccessSpec)
}

fn goal_deadline(
  store: Store,
  goal_id: String,
) -> Result(Int, OrchestrationError) {
  budget_store.get(store, goal_id)
  |> result.map(fn(entry) { entry.ledger.deadline_at })
  |> result.map_error(BudgetFailed)
}

fn target_node(target: String) -> Result(String, OrchestrationError) {
  case string.starts_with(target, "/svc/") {
    True -> {
      let node_name = string.drop_start(target, 5)
      case node_name != "" && !string.contains(node_name, "/") {
        True -> Ok(node_name)
        False -> Error(InvalidState(reason: "invalid service target"))
      }
    }
    False -> Error(InvalidState(reason: "invalid service target"))
  }
}

fn journal_error_reason(error: journal.JournalError) -> String {
  case error {
    journal.BudgetFailed(budget_store.LimitExceeded(_)) ->
      "compensation budget exceeded"
    _ -> "compensation journal failed"
  }
}

fn int_min(left: Int, right: Int) -> Int {
  case left <= right {
    True -> left
    False -> right
  }
}

fn run(
  store: Store,
  operation: fn() -> Result(Nil, OrchestrationError),
) -> Result(Nil, OrchestrationError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  case operation() {
    Ok(Nil) -> exec(conn, "COMMIT")
    Error(error) -> {
      let _ = sqlight.exec("ROLLBACK", on: conn)
      Error(error)
    }
  }
}

fn exec(conn: Connection, sql: String) -> Result(Nil, OrchestrationError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}

fn invalid_data(message: String) -> sqlight.Error {
  sqlight.SqlightError(code: sqlight.GenericError, message:, offset: -1)
}
