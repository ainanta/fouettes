%% NOTE: transport boundary: TLS 1.3 with mandatory peer certificates; protocol decisions stay in Gleam.
%% 传输边界：TLS 1.3 强制对端证书；协议决策保留在 Gleam。
-module(ninep_server_ffi).

-export([
    start_listener/7,
    stop_listener/1,
    read_frame/2,
    send_frame/2,
    close_socket/1,
    log_frame_too_large/2,
    log_invalid_frame_size/1,
    log_transport/1,
    await_forever/0,
    port_from_env/1,
    database_path_from_env/1,
    tls_paths_from_env/0
]).

%% Summary: own the TLS listener in its acceptor process and report the bound port.
%% 由 acceptor 进程持有 TLS 监听 socket，并报告绑定端口。
start_listener(Port, DatabasePath, Sender, CaCertificate, ServerCertificate, ServerKey, RevocationPath) ->
    case certificate_ffi:load_revocations(RevocationPath) of
        {error, Message} -> {error, Message};
        {ok, RevokedSerials} ->
            case application:ensure_all_started(ssl) of
                {ok, _} ->
                    Parent = self(),
                    Pid = spawn(fun() ->
                        acceptor(
                            Port, DatabasePath, Sender, CaCertificate, ServerCertificate, ServerKey,
                            RevokedSerials, Parent
                        )
                    end),
                    receive
                        {Pid, {ok, BoundPort}} -> {ok, {Pid, BoundPort}};
                        {Pid, {error, Message}} -> {error, Message}
                    after 5000 ->
                        exit(Pid, shutdown),
                        {error, <<"listener start timeout">>}
                    end;
                {error, _} -> {error, <<"TLS application could not start">>}
            end
    end.

acceptor(Port, DatabasePath, Sender, CaCertificate, ServerCertificate, ServerKey, Revoked, Parent) ->
    Options = [
        binary,
        {packet, raw},
        {active, false},
        {reuseaddr, true},
        {ip, {127, 0, 0, 1}},
        {versions, ['tlsv1.3']},
        {verify, verify_peer},
        {fail_if_no_peer_cert, true},
        {cacertfile, CaCertificate},
        {certfile, ServerCertificate},
        {keyfile, ServerKey},
        {verify_fun, {fun verify_peer_certificate/3, Revoked}}
    ],
    case ssl:listen(Port, Options) of
        {ok, Socket} ->
            {ok, {_, BoundPort}} = ssl:sockname(Socket),
            Parent ! {self(), {ok, BoundPort}},
            accept_loop(Socket, DatabasePath, Sender);
        {error, Reason} ->
            Parent ! {self(), {error, reason_message(Reason)}}
    end.

accept_loop(Listener, DatabasePath, Sender) ->
    case ssl:transport_accept(Listener) of
        {ok, Socket} ->
            Pid = spawn(fun() -> handshake_owner(Socket, DatabasePath, Sender) end),
            case ssl:controlling_process(Socket, Pid) of
                ok -> Pid ! start;
                {error, _} ->
                    exit(Pid, shutdown),
                    ssl:close(Socket)
            end,
            accept_loop(Listener, DatabasePath, Sender);
        {error, closed} ->
            nil;
        {error, Reason} ->
            log_transport(reason_message(Reason)),
            accept_loop(Listener, DatabasePath, Sender)
    end.

handshake_owner(Socket, DatabasePath, Sender) ->
    receive
        start -> handshake(Socket, DatabasePath, Sender)
    after 5000 ->
        ssl:close(Socket)
    end.

handshake(Socket, DatabasePath, Sender) ->
    case ssl:handshake(Socket, 5000) of
        {ok, TlsSocket} ->
            case ssl:peercert(TlsSocket) of
                {ok, Der} ->
                    case certificate_ffi:approval_identity_from_der(Der) of
                        {ok, {Name, KeyClass, NodeClass}} ->
                            Fingerprint = certificate_ffi:fingerprint_from_der(Der),
                            'ninep@server':serve_connection(
                                TlsSocket, DatabasePath, Sender, Name, KeyClass, NodeClass, Fingerprint
                            );
                        {error, Message} ->
                            log_transport(Message),
                            ssl:close(TlsSocket)
                    end;
                {error, _} ->
                    log_transport(<<"TLS peer certificate is unavailable">>),
                    ssl:close(TlsSocket)
            end;
        {error, Reason} ->
            log_transport(reason_message(Reason)),
            ssl:close(Socket)
    end.

verify_peer_certificate(_, {bad_cert, Reason}, _) ->
    {fail, Reason};
verify_peer_certificate(Certificate, valid_peer, Revoked) ->
    case certificate_ffi:is_revoked(Certificate, Revoked) of
        true -> {fail, <<"certificate revoked">>};
        false ->
            case certificate_ffi:approval_identity_from_der(Certificate) of
                {ok, _} -> {valid, Revoked};
                {error, Reason} -> {fail, Reason}
            end
    end;
verify_peer_certificate(Certificate, valid, Revoked) ->
    case certificate_ffi:is_revoked(Certificate, Revoked) of
        true -> {fail, <<"certificate revoked">>};
        false -> {valid, Revoked}
    end;
verify_peer_certificate(_, _, Revoked) ->
    {unknown, Revoked}.

stop_listener(Pid) ->
    exit(Pid, shutdown),
    nil.

%% Summary: read the little-endian size before allocating or reading a body.
%% 先读取小端长度，再分配或读取消息体。
read_frame(Socket, Limit) ->
    case ssl:recv(Socket, 4) of
        {ok, <<Size:32/little-unsigned-integer>>} when Size > Limit ->
            {error, {frame_too_large, Size, Limit}};
        {ok, <<Size:32/little-unsigned-integer>>} when Size < 7 ->
            {error, {invalid_frame_size, Size}};
        {ok, <<Size:32/little-unsigned-integer>> = Prefix} ->
            case ssl:recv(Socket, Size - 4) of
                {ok, Body} -> {ok, <<Prefix/binary, Body/binary>>};
                {error, closed} -> {error, closed};
                {error, Reason} -> {error, {transport, reason_message(Reason)}}
            end;
        {error, closed} ->
            {error, closed};
        {error, Reason} ->
            {error, {transport, reason_message(Reason)}}
    end.

send_frame(Socket, Frame) ->
    case ssl:send(Socket, Frame) of
        ok -> {ok, nil};
        {error, Reason} -> {error, reason_message(Reason)}
    end.

close_socket(Socket) ->
    _ = ssl:close(Socket),
    nil.

log_frame_too_large(Size, Limit) ->
    logger:warning("9P frame size ~B exceeds negotiated msize ~B; closing connection", [Size, Limit]),
    nil.

log_invalid_frame_size(Size) ->
    logger:warning("9P frame size ~B is smaller than the header; closing connection", [Size]),
    nil.

log_transport(Message) ->
    logger:warning("9P transport closed: ~ts", [Message]),
    nil.

await_forever() ->
    receive
    after infinity -> nil
    end.

database_path_from_env(Default) ->
    case os:getenv("FOUETTES_HUB_DB_PATH") of
        false -> {ok, Default};
        "" -> {error, <<"FOUETTES_HUB_DB_PATH must not be empty">>};
        Path -> {ok, unicode:characters_to_binary(Path)}
    end.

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

reason_message(Reason) ->
    iolist_to_binary(io_lib:format("~p", [Reason])).
