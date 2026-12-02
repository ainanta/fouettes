#!/usr/bin/env escript
%% NOTE: test-only local input to the Hub planner; all assertions use public reports.
%% 仅作 Hub planner 的本地测试输入；全部断言使用公开报告。
main([Root, Database, GoalId]) ->
    Paths = filelib:wildcard(Root ++ "/hub/build/dev/erlang/*/ebin"),
    ok = code:add_paths(Paths),
    {ok, Store} = store@connection:open(list_to_binary(Database)),
    Result = goal@engine:request_replan(
        Store,
        list_to_binary(GoalId),
        <<"e2e-replan-driver">>,
        goal@runtime:occurred_at(),
        goal@runtime:now()
    ),
    {ok, nil} = store@connection:close(Store),
    case Result of
        {ok, {replan_rejected, _} = Decision} ->
            io:format("~p~n", [Decision]);
        {ok, Decision} ->
            io:format(standard_error, "unexpected replan decision: ~p~n", [Decision]),
            halt(1);
        {error, Reason} ->
            io:format(standard_error, "replan request failed: ~p~n", [Reason]),
            halt(1)
    end;
main(_) ->
    io:format(standard_error, "usage: replan_driver ROOT DATABASE GOAL_ID~n", []),
    halt(2).
