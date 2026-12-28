%% NOTE: test-only boundary for asserting the encoder's documented panic
%% contract without aborting the test runner. 测试专用边界：在不中止测试运行器的情况下
%% 断言编码器按契约 panic。
-module(cbor_test_ffi).

-export([encode_is_rejected/1]).

encode_is_rejected(Value) ->
    try cbor_gleam:encode(Value) of
        _ -> false
    catch
        _:_ -> true
    end.
