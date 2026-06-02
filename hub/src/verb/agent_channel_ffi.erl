%% NOTE: connection ownership stays in one process; stale exits cannot remove replacements.
%% 连接属主关系集中在单进程；过期退出无法删除替代连接。
-module(agent_channel_ffi).

-export([
    start_manager/0,
    register_connection/2,
    unregister_connection/2,
    send_to_node/3
]).

start_manager() ->
    spawn(fun() -> loop(#{}, #{}) end).

register_connection(Manager, NodeName) ->
    call(Manager, {register, self(), NodeName}).

unregister_connection(Manager, NodeName) ->
    Manager ! {unregister, self(), NodeName},
    nil.

send_to_node(Manager, NodeName, Encoded) ->
    call(Manager, {send, NodeName, Encoded}).

call(Manager, Request) ->
    Reference = make_ref(),
    Manager ! {call, self(), Reference, Request},
    receive
        {Reference, Reply} -> Reply
    after 6000 ->
        {error, <<"connection registry timed out">>}
    end.

loop(Nodes, Monitors) ->
    receive
        {call, From, Reference, {register, Owner, NodeName}} ->
            {NextNodes, NextMonitors} = register(Owner, NodeName, Nodes, Monitors),
            From ! {Reference, {ok, nil}},
            loop(NextNodes, NextMonitors);
        {call, From, Reference, {send, NodeName, Encoded}} ->
            Reply = deliver(NodeName, Encoded, Nodes, Monitors),
            From ! {Reference, Reply},
            loop(Nodes, Monitors);
        {unregister, Owner, NodeName} ->
            {NextNodes, NextMonitors} = unregister(Owner, NodeName, Nodes, Monitors),
            loop(NextNodes, NextMonitors);
        {_ExpiredReference, {ok, nil}} ->
            loop(Nodes, Monitors);
        {_ExpiredReference, {error, _Reason}} ->
            loop(Nodes, Monitors);
        {'DOWN', Reference, process, Owner, _Reason} ->
            {NextNodes, NextMonitors} = remove_down(Reference, Owner, Nodes, Monitors),
            loop(NextNodes, NextMonitors)
    end.

register(Owner, NodeName, Nodes, Monitors) ->
    {WithoutOldNodes, WithoutOldMonitors} = case maps:get(NodeName, Nodes, undefined) of
        undefined -> {Nodes, Monitors};
        Owner -> remove_owner(Owner, NodeName, Nodes, Monitors);
        OldOwner ->
            OldOwner ! replaced,
            remove_owner(OldOwner, NodeName, Nodes, Monitors)
    end,
    Reference = erlang:monitor(process, Owner),
    {
        WithoutOldNodes#{NodeName => Owner},
        WithoutOldMonitors#{Owner => {NodeName, Reference}}
    }.

unregister(Owner, NodeName, Nodes, Monitors) ->
    case maps:get(NodeName, Nodes, undefined) of
        Owner -> remove_owner(Owner, NodeName, Nodes, Monitors);
        _ -> {Nodes, Monitors}
    end.

remove_owner(Owner, NodeName, Nodes, Monitors) ->
    case maps:get(Owner, Monitors, undefined) of
        {NodeName, Reference} ->
            erlang:demonitor(Reference, [flush]),
            {maps:remove(NodeName, Nodes), maps:remove(Owner, Monitors)};
        _ ->
            {Nodes, Monitors}
    end.

remove_down(Reference, Owner, Nodes, Monitors) ->
    case maps:get(Owner, Monitors, undefined) of
        {NodeName, Reference} ->
            {maps:remove(NodeName, Nodes), maps:remove(Owner, Monitors)};
        _ ->
            {Nodes, Monitors}
    end.

deliver(NodeName, Encoded, Nodes, Monitors) ->
    case maps:get(NodeName, Nodes, undefined) of
        undefined -> {error, <<"node connection is unavailable">>};
        Owner ->
            Reference = make_ref(),
            Owner ! {send_intent, self(), Reference, Encoded},
            await_delivery(Reference, Owner, maps:get(Owner, Monitors))
    end.

await_delivery(Reference, Owner, {_NodeName, Monitor}) ->
    receive
        {Reference, {ok, nil}} -> {ok, nil};
        {Reference, {error, Reason}} -> {error, Reason};
        {'DOWN', Monitor, process, Owner, _Reason} ->
            {error, <<"node connection closed during send">>}
    after 5000 ->
        {error, <<"node connection send timed out">>}
    end.
