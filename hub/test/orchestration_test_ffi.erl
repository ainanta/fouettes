%% Deterministic clock injection with unique test identifiers.
%% 使用唯一测试标识的确定性时钟注入。
-module(orchestration_test_ffi).
-export([metadata/1]).

metadata(Now) ->
    Identifier = erlang:unique_integer([monotonic, positive]),
    IntentId = <<Identifier:128/big-unsigned-integer>>,
    Key = string:lowercase(binary:encode_hex(IntentId)),
    {IntentId, Key, Now, <<"2026-11-22T00:00:00.000Z">>}.
