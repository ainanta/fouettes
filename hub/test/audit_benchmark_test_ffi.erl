%% TEST ONLY: monotonic wall-clock measurement for the durable pipeline benchmark.
%% 仅测试：持久管道基准的单调时钟测量。
-module(audit_benchmark_test_ffi).

-export([elapsed_microseconds/1]).

elapsed_microseconds(Operation) ->
    {Elapsed, nil} = timer:tc(Operation),
    Elapsed.
