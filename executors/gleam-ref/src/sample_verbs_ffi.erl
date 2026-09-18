%% NOTE: helper execution is fixed to python3 with literal arguments; stdout is bounded and stderr is never returned. helper 执行固定使用 python3 与字面参数；stdout 有界，stderr 绝不返回。
-module(sample_verbs_ffi).

-export([run/3]).

-define(MAX_OUTPUT_BYTES, 65536).

run(Runtime, Arguments, Deadline) ->
    Timeout = erlang:max(0, Deadline - erlang:system_time(millisecond)),
    case Timeout > 0 of
        false -> {error, timed_out};
        true ->
            case os:find_executable("python3") of
                false -> {error, failed};
                Python ->
                    Port = open_port({spawn_executable, Python}, [
                        {args, [unicode:characters_to_list(Value) || Value <- [Runtime | Arguments]]},
                        binary,
                        exit_status,
                        stderr_to_stdout
                    ]),
                    await(Port, Deadline, [])
            end
    end.

await(Port, Deadline, Acc) ->
    Timeout = erlang:max(0, Deadline - erlang:system_time(millisecond)),
    receive
        {Port, {data, Data}} ->
            Size = iolist_size([Acc, Data]),
            case Size =< ?MAX_OUTPUT_BYTES of
                true -> await(Port, Deadline, [Acc, Data]);
                false ->
                    _ = port_close(Port),
                    {error, failed}
            end;
        {Port, {exit_status, 0}} -> {ok, iolist_to_binary(Acc)};
        {Port, {exit_status, _}} -> {error, failed}
    after Timeout ->
        _ = port_close(Port),
        {error, timed_out}
    end.
