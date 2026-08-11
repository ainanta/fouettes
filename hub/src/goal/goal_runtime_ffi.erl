%% Infrastructure clock, entropy and canonical Crockford Base32 for goal identifiers.
%% Goal 标识符使用的基础设施时钟、熵源与规范 Crockford Base32。
-module(goal_runtime_ffi).
-export([metadata/0, occurred_at/0, now/0]).

%% Summary: return {GoalId, Rfc3339Utc, UnixMilliseconds} from one clock reading.
%% 从同一次时钟读取返回 {GoalId、RFC 3339 UTC、Unix 毫秒}。
metadata() ->
    Now = erlang:system_time(millisecond),
    Random = crypto:strong_rand_bytes(10),
    GoalId = encode_ulid(<<Now:48/big-unsigned-integer, Random/binary>>),
    {GoalId, rfc3339(Now), Now}.

occurred_at() ->
    rfc3339(erlang:system_time(millisecond)).

%% Summary: return Unix milliseconds from the infrastructure clock.
%% 从基础设施时钟返回 Unix 毫秒。
now() ->
    erlang:system_time(millisecond).

rfc3339(Now) ->
    unicode:characters_to_binary(
        calendar:system_time_to_rfc3339(Now, [{unit, millisecond}, {offset, "Z"}])
    ).

encode_ulid(<<Value:128/big-unsigned-integer>>) ->
    Alphabet = <<"0123456789ABCDEFGHJKMNPQRSTVWXYZ">>,
    << <<(binary:at(Alphabet, (Value bsr (125 - Position * 5)) band 16#1f))>>
     || Position <- lists:seq(0, 25) >>.
