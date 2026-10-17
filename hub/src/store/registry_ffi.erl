-module(registry_ffi).

-export([visible_verbs_query/0]).

%% NOTE: the SQL resource is shared verbatim with the CLI renderer; no query result is retained.
%% SQL 资源与 CLI 渲染器逐字共享；不保留任何查询结果。
visible_verbs_query() ->
    case code:priv_dir(hub) of
        {error, _} ->
            {error, nil};
        Directory ->
            Path = filename:join([Directory, "queries", "verbs_for_node_class.sql"]),
            case file:read_file(Path) of
                {ok, Contents} -> {ok, Contents};
                {error, _} -> {error, nil}
            end
    end.
