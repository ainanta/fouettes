%% NOTE: test-only temporary directories use unique names and recursive cleanup is confined to those paths. 测试专用临时目录使用唯一名称，递归清理仅限这些路径。
-module(hot_reload_test_ffi).
-export([temporary_directory/0, remove_directory/1]).

temporary_directory() ->
    Unique = erlang:unique_integer([positive, monotonic]),
    Name = <<"fouettes-gleam-ref-", (integer_to_binary(Unique))/binary>>,
    Path = filename:join(<<"/tmp">>, Name),
    ok = filelib:ensure_dir(filename:join(Path, <<"placeholder">>)),
    Path.

remove_directory(Path) ->
    _ = file:del_dir_r(Path),
    nil.
