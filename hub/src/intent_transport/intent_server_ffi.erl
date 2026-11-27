%% NOTE: Intent transport uses TLS 1.3, mandatory peer certificates and packet=4 boundaries.
%% Intent 传输使用 TLS 1.3、强制对端证书及 packet=4 帧边界。
-module(intent_server_ffi).

-export([
    start_listener/8,
    stop_listener/1,
    activate_socket/1,
    next_event/0,
    send_frame/2,
    reply/3,
    close_socket/1,
    unix_time_ms/0,
    rfc3339_now/0,
    sleep/1,
    log_transport/1,
    log_response/1,
    log_executor_event/3,
    print_listener/1,
    port_from_env/1
]).

start_listener(Port, DatabasePath, Manager, CaCertificate, ServerCertificate, ServerKey, RevocationPath, Plans) ->
    case certificate_ffi:load_revocations(RevocationPath) of
        {error, Message} -> {error, Message};
        {ok, RevokedSerials} ->
            case application:ensure_all_started(ssl) of
                {ok, _} ->
                    Parent = self(),
                    Pid = spawn(fun() ->
                        acceptor(
                            Port, DatabasePath, Manager, CaCertificate, ServerCertificate,
                            ServerKey, RevokedSerials, Plans, Parent
                        )
                    end),
                    receive
                        {Pid, {ok, BoundPort}} -> {ok, {Pid, BoundPort}};
                        {Pid, {error, Message}} -> {error, Message}
                    after 5000 ->
                        exit(Pid, shutdown),
                        {error, <<"Intent listener start timeout">>}
                    end;
                {error, _} -> {error, <<"TLS application could not start">>}
            end
    end.

acceptor(Port, DatabasePath, Manager, CaCertificate, ServerCertificate, ServerKey, Revoked, Plans, Parent) ->
    Options = [
        binary,
        {packet, 4},
        {packet_size, 1048576},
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
            spawn_link(fun() -> 'intent_transport@server':run_reaper(DatabasePath, Manager, Plans) end),
            Parent ! {self(), {ok, BoundPort}},
            accept_loop(Socket, DatabasePath, Manager);
        {error, Reason} ->
            Parent ! {self(), {error, reason_message(Reason)}}
    end.

accept_loop(Listener, DatabasePath, Manager) ->
    case ssl:transport_accept(Listener) of
        {ok, Socket} ->
            Pid = spawn(fun() -> handshake_owner(Socket, DatabasePath, Manager) end),
            case ssl:controlling_process(Socket, Pid) of
                ok -> Pid ! start;
                {error, _} ->
                    exit(Pid, shutdown),
                    ssl:close(Socket)
            end,
            accept_loop(Listener, DatabasePath, Manager);
        {error, closed} ->
            nil;
        {error, Reason} ->
            log_transport(reason_message(Reason)),
            accept_loop(Listener, DatabasePath, Manager)
    end.

handshake_owner(Socket, DatabasePath, Manager) ->
    receive
        start -> handshake(Socket, DatabasePath, Manager)
    after 5000 ->
        ssl:close(Socket)
    end.

handshake(Socket, DatabasePath, Manager) ->
    case ssl:handshake(Socket, 5000) of
        {ok, TlsSocket} ->
            case ssl:peercert(TlsSocket) of
                {ok, Der} ->
                    case certificate_ffi:identity_from_der(Der) of
                        {ok, {Name, _KeyClass, NodeClass}} ->
                            Fingerprint = certificate_ffi:fingerprint_from_der(Der),
                            'intent_transport@server':serve_connection(
                                TlsSocket, DatabasePath, Manager, Name, NodeClass, Fingerprint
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
            case certificate_ffi:identity_from_der(Certificate) of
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

activate_socket(Socket) ->
    case ssl:setopts(Socket, [{active, true}]) of
        ok -> {ok, nil};
        {error, Reason} -> {error, reason_message(Reason)}
    end.

next_event() ->
    receive
        {ssl, _Socket, Bytes} -> {agent_frame, Bytes};
        {ssl_closed, _Socket} -> closed;
        {ssl_error, _Socket, Reason} -> {transport_failed, reason_message(Reason)};
        {send_intent, From, Reference, Encoded} -> {deliver, From, Reference, Encoded};
        replaced -> replaced;
        _Other -> next_event()
    end.

send_frame(Socket, Frame) ->
    case ssl:send(Socket, Frame) of
        ok -> {ok, nil};
        {error, Reason} -> {error, reason_message(Reason)}
    end.

reply(From, Reference, Outcome) ->
    From ! {Reference, Outcome},
    nil.

close_socket(Socket) ->
    _ = ssl:close(Socket),
    nil.

unix_time_ms() ->
    os:system_time(millisecond).

rfc3339_now() ->
    unicode:characters_to_binary(
        calendar:system_time_to_rfc3339(os:system_time(millisecond), [
            {unit, millisecond},
            {offset, "Z"}
        ])
    ).

sleep(Milliseconds) ->
    timer:sleep(Milliseconds),
    nil.

log_transport(Message) ->
    logger:warning("Intent transport closed: ~ts", [Message]),
    nil.

log_response(Status) ->
    logger:notice("Agent response received: ~ts", [Status]),
    nil.

log_executor_event(Executor, Category, Reason) ->
    logger:notice(
        "Agent executor event: executor=~ts category=~ts reason=~ts",
        [Executor, Category, Reason]
    ),
    nil.

print_listener(Port) ->
    io:format("Intent uplink listening on 127.0.0.1:~B~n", [Port]),
    nil.

port_from_env(Default) ->
    case os:getenv("FOUETTES_HUB_INTENT_PORT") of
        false -> {ok, Default};
        Text -> parse_port(Text)
    end.

parse_port(Text) ->
    try list_to_integer(Text) of
        Port when Port >= 0, Port =< 65535 -> {ok, Port};
        _ -> {error, <<"FOUETTES_HUB_INTENT_PORT must be between 0 and 65535">>}
    catch
        error:badarg -> {error, <<"FOUETTES_HUB_INTENT_PORT must be an integer">>}
    end.

reason_message(Reason) ->
    iolist_to_binary(io_lib:format("~p", [Reason])).
