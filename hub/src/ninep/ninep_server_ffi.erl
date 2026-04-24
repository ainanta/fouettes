%% NOTE: transport boundary: passive gen_tcp only; protocol decisions stay in Gleam.
%% 传输边界：仅使用被动 gen_tcp；协议决策保留在 Gleam。
-module(ninep_server_ffi).

-export([
    start_listener/2,
    stop_listener/1,
    await_start/0,
    read_frame/2,
    send_frame/2,
    close_socket/1,
    log_frame_too_large/2,
    log_invalid_frame_size/1,
    log_transport/1,
    await_forever/0,
    port_from_env/1,
    database_path_from_env/1
]).

%% Summary: own the listener in its acceptor process and report the bound port.
%% 由 acceptor 进程持有监听 socket，并报告绑定端口。
start_listener(Port, DatabasePath) ->
    Parent = self(),
    Pid = spawn(fun() -> acceptor(Port, DatabasePath, Parent) end),
    receive
        {Pid, {ok, BoundPort}} -> {ok, {Pid, BoundPort}};
        {Pid, {error, Message}} -> {error, Message}
    after 5000 ->
        exit(Pid, shutdown),
        {error, <<"listener start timeout">>}
    end.

acceptor(Port, DatabasePath, Parent) ->
    Options = [
        binary,
        {packet, raw},
        {active, false},
        {reuseaddr, true},
        {ip, {127, 0, 0, 1}}
    ],
    case gen_tcp:listen(Port, Options) of
        {ok, Socket} ->
            {ok, {_, BoundPort}} = inet:sockname(Socket),
            Parent ! {self(), {ok, BoundPort}},
            accept_loop(Socket, DatabasePath);
        {error, Reason} ->
            Parent ! {self(), {error, reason_message(Reason)}}
    end.

accept_loop(Listener, DatabasePath) ->
    case gen_tcp:accept(Listener) of
        {ok, Socket} ->
            Pid = spawn('ninep@server', serve_connection, [Socket, DatabasePath]),
            case gen_tcp:controlling_process(Socket, Pid) of
                ok -> Pid ! start;
                {error, _} ->
                    exit(Pid, shutdown),
                    gen_tcp:close(Socket)
            end,
            accept_loop(Listener, DatabasePath);
        {error, closed} ->
            nil;
        {error, Reason} ->
            log_transport(reason_message(Reason)),
            accept_loop(Listener, DatabasePath)
    end.

stop_listener(Pid) ->
    exit(Pid, shutdown),
    nil.

await_start() ->
    receive
        start -> {ok, nil}
    after 5000 ->
        {error, nil}
    end.

%% Summary: read the little-endian size before allocating or reading a body.
%% 先读取小端长度，再分配或读取消息体。
read_frame(Socket, Limit) ->
    case gen_tcp:recv(Socket, 4) of
        {ok, <<Size:32/little-unsigned-integer>>} when Size > Limit ->
            {error, {frame_too_large, Size, Limit}};
        {ok, <<Size:32/little-unsigned-integer>>} when Size < 7 ->
            {error, {invalid_frame_size, Size}};
        {ok, <<Size:32/little-unsigned-integer>> = Prefix} ->
            case gen_tcp:recv(Socket, Size - 4) of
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
    case gen_tcp:send(Socket, Frame) of
        ok -> {ok, nil};
        {error, Reason} -> {error, reason_message(Reason)}
    end.

close_socket(Socket) ->
    _ = gen_tcp:close(Socket),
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

parse_port(Text) ->
    try list_to_integer(Text) of
        Port when Port >= 0, Port =< 65535 -> {ok, Port};
        _ -> {error, <<"FOUETTES_HUB_9P_PORT must be between 0 and 65535">>}
    catch
        error:badarg -> {error, <<"FOUETTES_HUB_9P_PORT must be an integer">>}
    end.

reason_message(Reason) ->
    iolist_to_binary(io_lib:format("~p", [Reason])).
