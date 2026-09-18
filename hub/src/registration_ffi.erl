%% NOTE: this server-side registration command signs in memory; verification still loads only public certificates. 此服务端注册命令仅在内存中签名；验签仍只加载公开证书。
-module(registration_ffi).

-export([plain_arguments/0, read_file/1, required_env/1, optional_env/1, sign/2]).

%% Summary: return literal command arguments without shell expansion. 返回不经 shell 展开的字面命令参数。
plain_arguments() ->
    [unicode:characters_to_binary(Value) || Value <- init:get_plain_arguments()].

%% Summary: read a registration definition without exposing filesystem diagnostics. 读取注册定义，不暴露文件系统诊断。
read_file(Path) ->
    case file:read_file(Path) of
        {ok, Contents} -> {ok, Contents};
        {error, _} -> {error, <<"registration definition cannot be read">>}
    end.

%% Summary: require a non-empty server-local environment value. 要求服务端本地环境值非空。
required_env(Name) ->
    case os:getenv(unicode:characters_to_list(Name)) of
        false -> {error, <<"required registration environment is missing">>};
        "" -> {error, <<"required registration environment is missing">>};
        Value -> {ok, unicode:characters_to_binary(Value)}
    end.

%% Summary: read an optional non-empty environment value. 读取可选的非空环境值。
optional_env(Name) ->
    case os:getenv(unicode:characters_to_list(Name)) of
        false -> {error, nil};
        "" -> {error, nil};
        Value -> {ok, unicode:characters_to_binary(Value)}
    end.

%% Summary: sign one payload with an unencrypted Ed25519 reviewer key. 使用未加密 Ed25519 reviewer 密钥签署一个载荷。
sign(PrivateKeyPath, Payload) ->
    case file:read_file(PrivateKeyPath) of
        {ok, Pem} ->
            case public_key:pem_decode(Pem) of
                [Entry] ->
                    case public_key:pem_entry_decode(Entry) of
                        {'ECPrivateKey', _, PrivateKey, {namedCurve, {1,3,101,112}}, _, _} ->
                            {ok, crypto:sign(eddsa, none, Payload, [PrivateKey, ed25519])};
                        _ -> {error, nil}
                    end;
                _ -> {error, nil}
            end;
        {error, _} -> {error, nil}
    end.
