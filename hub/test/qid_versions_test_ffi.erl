%% NOTE: test-only fan-out runner; each operation owns its resources and returns
%% a Gleam Result. 测试专用并发执行器；每个操作自行管理资源并返回 Gleam Result。
-module(qid_versions_test_ffi).

-export([run_concurrently/1]).

run_concurrently(Operations) ->
    Parent = self(),
    Refs = [
        begin
            Ref = make_ref(),
            spawn(fun() -> Parent ! {qid_version_done, Ref, Operation()} end),
            Ref
        end
     || Operation <- Operations
    ],
    collect(Refs, []).

collect([], Acc) ->
    {ok, lists:reverse(Acc)};
collect(Refs, Acc) ->
    receive
        {qid_version_done, Ref, Result} ->
            case lists:member(Ref, Refs) of
                true -> collect(lists:delete(Ref, Refs), [Result | Acc]);
                false -> collect(Refs, Acc)
            end
    after 40000 ->
        {error, <<"concurrent operations timed out">>}
    end.
