%% Infrastructure clock and entropy for standalone Intent metadata.
%% 独立 Intent 元数据使用的基础设施时钟与熵源。
-module(verb_runtime_ffi).
-export([execution_metadata/1]).

execution_metadata(TimeoutMs) ->
    Now = erlang:system_time(millisecond),
    Random = crypto:strong_rand_bytes(10),
    IntentId = <<Now:48/big-unsigned-integer, Random/binary>>,
    IdempotencyKey = string:lowercase(binary:encode_hex(IntentId)),
    {IntentId, IdempotencyKey, Now, Now + TimeoutMs}.
