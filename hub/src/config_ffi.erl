%% NOTE: server environment parsing stays outside protocol and business logic.
%% 服务端环境变量解析保留在协议与业务逻辑之外。
-module(config_ffi).

-export([
    port_from_env/1,
    database_path_from_env/1,
    tls_paths_from_env/0
]).

%% Summary: read the hub database path, rejecting an explicitly empty value.
%% 读取 Hub 数据库路径，并拒绝显式设置的空值。
database_path_from_env(Default) ->
    case os:getenv("FOUETTES_HUB_DB_PATH") of
        false -> {ok, Default};
        "" -> {error, <<"FOUETTES_HUB_DB_PATH must not be empty">>};
        Path -> {ok, unicode:characters_to_binary(Path)}
    end.

%% Summary: read a valid TCP port or report the first invalid value.
%% 读取合法 TCP 端口，或报告首个非法值。
port_from_env(Default) ->
    case os:getenv("FOUETTES_HUB_9P_PORT") of
        false -> {ok, Default};
        Text -> parse_port(Text)
    end.

%% Summary: require every TLS path; no partial or insecure fallback exists.
%% 要求全部 TLS 路径；不存在部分配置或不安全回退。
tls_paths_from_env() ->
    Names = [
        "FOUETTES_HUB_TLS_CA_CERT",
        "FOUETTES_HUB_TLS_SERVER_CERT",
        "FOUETTES_HUB_TLS_SERVER_KEY",
        "FOUETTES_HUB_TLS_REVOCATIONS"
    ],
    tls_paths_from_env(Names, []).

tls_paths_from_env([], Acc) ->
    {ok, list_to_tuple(lists:reverse(Acc))};
tls_paths_from_env([Name | Rest], Acc) ->
    case os:getenv(Name) of
        false -> {error, unicode:characters_to_binary(Name ++ " must be set")};
        "" -> {error, unicode:characters_to_binary(Name ++ " must not be empty")};
        Path -> tls_paths_from_env(Rest, [unicode:characters_to_binary(Path) | Acc])
    end.

parse_port(Text) ->
    try list_to_integer(Text) of
        Port when Port >= 0, Port =< 65535 -> {ok, Port};
        _ -> {error, <<"FOUETTES_HUB_9P_PORT must be between 0 and 65535">>}
    catch
        error:badarg -> {error, <<"FOUETTES_HUB_9P_PORT must be an integer">>}
    end.
