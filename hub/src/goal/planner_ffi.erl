%% Server-local playbook environment and bounded file loading without path disclosure.
%% 服务端本地 playbook 环境与有界文件加载，不披露路径诊断。
-module(planner_ffi).
-export([playbook_path/0, read_file/1]).

-define(MAX_PLAYBOOK_BYTES, 1048576).

playbook_path() ->
    case os:getenv("FOUETTES_HUB_PLAYBOOK_PATH") of
        false -> {error, nil};
        "" -> {error, nil};
        Value -> {ok, unicode:characters_to_binary(Value)}
    end.

read_file(Path) ->
    case file:read_file(Path) of
        {ok, Contents} when byte_size(Contents) =< ?MAX_PLAYBOOK_BYTES ->
            {ok, Contents};
        {ok, _} -> {error, <<"playbook exceeds the 1 MiB limit">>};
        {error, _} -> {error, <<"playbook cannot be read">>}
    end.
