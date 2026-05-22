%% NOTE: test-only Ed25519 signing; private fixtures never enter production modules.
%% 仅测试的 Ed25519 签名；私有夹具绝不进入生产模块。
-module(reviewer_test_ffi).

-export([sign/2]).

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
