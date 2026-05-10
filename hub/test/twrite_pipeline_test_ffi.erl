%% Process-local call trace and sent-byte recording for pipeline tests.
%% 管道测试使用的进程本地调用轨迹与发送字节记录。
-module(twrite_pipeline_test_ffi).
-export([reset/0, record_stage/1, record_send/1, trace/0, sent/0]).

reset() ->
    put(twrite_test_trace, []),
    put(twrite_test_sent, []),
    nil.

record_stage(Stage) ->
    put(twrite_test_trace, [Stage | get(twrite_test_trace)]),
    nil.

record_send(Bytes) ->
    put(twrite_test_sent, [Bytes | get(twrite_test_sent)]),
    nil.

trace() ->
    lists:reverse(get(twrite_test_trace)).

sent() ->
    lists:reverse(get(twrite_test_sent)).
