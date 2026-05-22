%% NOTE: test-only TLS client and minimal 9P exchange over real loopback sockets.
%% 仅测试的 TLS 客户端与真实回环 socket 上的最小 9P 交互。
-module(mtls_test_ffi).

-export([
    attach/4,
    attach_without_certificate/2,
    attach_tls12/4,
    walk_node/1,
    close/1
]).

attach(Port, CaCertificate, Certificate, PrivateKey) ->
    Options = client_options(CaCertificate, ['tlsv1.3']) ++ [
        {certfile, Certificate}, {keyfile, PrivateKey}
    ],
    connect_and_attach(Port, Options).

attach_without_certificate(Port, CaCertificate) ->
    connect_and_attach(Port, client_options(CaCertificate, ['tlsv1.3'])).

attach_tls12(Port, CaCertificate, Certificate, PrivateKey) ->
    Options = client_options(CaCertificate, ['tlsv1.2']) ++ [
        {certfile, Certificate}, {keyfile, PrivateKey}
    ],
    connect_and_attach(Port, Options).

client_options(CaCertificate, Versions) ->
    [
        binary,
        {active, false},
        {verify, verify_peer},
        {cacertfile, CaCertificate},
        {versions, Versions},
        {server_name_indication, "localhost"},
        {customize_hostname_check, [
            {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
        ]}
    ].

connect_and_attach(Port, Options) ->
    case ssl:connect({127, 0, 0, 1}, Port, Options, 5000) of
        {ok, Socket} ->
            case request(Socket, 100, 1, <<
                65540:32/little-unsigned-integer,
                8:16/little-unsigned-integer,
                "9P2000.L"
            >>) of
                {ok, <<101, 1:16/little-unsigned-integer, _/binary>>} ->
                    attach_root(Socket);
                _ ->
                    ssl:close(Socket),
                    {error, nil}
            end;
        {error, _} -> {error, nil}
    end.

attach_root(Socket) ->
    Body = <<
        1:32/little-unsigned-integer,
        16#FFFFFFFF:32/little-unsigned-integer,
        (byte_size(<<"operations-key">>)):16/little-unsigned-integer,
        "operations-key",
        1:16/little-unsigned-integer,
        "/",
        0:32/little-unsigned-integer
    >>,
    case request(Socket, 104, 2, Body) of
        {ok, <<105, 2:16/little-unsigned-integer, _/binary>>} -> {ok, Socket};
        _ ->
            ssl:close(Socket),
            {error, nil}
    end.

walk_node(Socket) ->
    Body = <<
        1:32/little-unsigned-integer,
        2:32/little-unsigned-integer,
        1:16/little-unsigned-integer,
        4:16/little-unsigned-integer,
        "node"
    >>,
    case request(Socket, 110, 3, Body) of
        {ok, <<111, 3:16/little-unsigned-integer, _/binary>>} -> {ok, <<"allowed">>};
        {ok, <<7, 3:16/little-unsigned-integer, 2:32/little-unsigned-integer>>} ->
            {ok, <<"enoent">>};
        _ -> {error, nil}
    end.

request(Socket, Opcode, Tag, Body) ->
    Size = byte_size(Body) + 7,
    Frame = <<Size:32/little-unsigned-integer, Opcode, Tag:16/little-unsigned-integer, Body/binary>>,
    case ssl:send(Socket, Frame) of
        ok ->
            case ssl:recv(Socket, 4, 5000) of
                {ok, <<ResponseSize:32/little-unsigned-integer>>} ->
                    ssl:recv(Socket, ResponseSize - 4, 5000);
                {error, _} = Error -> Error
            end;
        {error, _} = Error -> Error
    end.

close(Socket) ->
    _ = ssl:close(Socket),
    nil.
