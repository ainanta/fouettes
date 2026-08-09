%% NOTE: infrastructure-only YAML construction; schema decisions stay in pure Gleam.
%% 仅负责 YAML 构造的基础设施边界；schema 判断保留在纯 Gleam 中。
-module(manifest_yaml_ffi).

-include_lib("yamerl/include/yamerl_errors.hrl").
-include_lib("yamerl/include/yamerl_nodes.hrl").

-export([parse/1]).

-define(MAX_DEPTH, 128).

parse(Source) ->
    case application:ensure_all_started(yamerl) of
        {ok, _} -> construct(Source);
        {error, _} -> {error, {yaml_error, 1, 1, <<"YAML parser unavailable">>}}
    end.

construct(Source) ->
    Options = [
        detailed_constr,
        {keep_duplicate_keys, true},
        {str_node_as_binary, true},
        {schema, core}
    ],
    try yamerl_constr:string(Source, Options) of
        Documents -> {ok, [document_node(Document) || Document <- Documents]}
    catch
        throw:{yamerl_exception, Errors} -> {error, first_error(Errors)};
        throw:#yamerl_parsing_error{} = Error -> {error, parsing_error(Error)};
        throw:{manifest_depth_limit, Line, Column} ->
            {error, {yaml_error, Line, Column, <<"YAML nesting exceeds 128 levels">>}};
        _:_ -> {error, {yaml_error, 1, 1, <<"YAML construction failed">>}}
    end.

document_node(#yamerl_doc{root = Root}) -> node(Root, 0).

node(Node, Depth) when Depth > ?MAX_DEPTH ->
    throw({manifest_depth_limit, line(Node), column(Node)});
node(#yamerl_map{pres = Pres, pairs = Pairs}, Depth) ->
    {<<"map">>, line(Pres), column(Pres),
        [{node(Key, Depth + 1), node(Value, Depth + 1)} || {Key, Value} <- Pairs]};
node(#yamerl_seq{pres = Pres, entries = Entries}, Depth) ->
    {<<"seq">>, line(Pres), column(Pres), [node(Item, Depth + 1) || Item <- Entries]};
node(#yamerl_str{pres = Pres, text = Text}, _) ->
    {<<"str">>, line(Pres), column(Pres), Text};
node(#yamerl_int{pres = Pres, value = Value}, _) ->
    {<<"int">>, line(Pres), column(Pres), Value};
node(#yamerl_float{pres = Pres, value = Value}, _) when is_float(Value) ->
    {<<"float">>, line(Pres), column(Pres), Value};
node(#yamerl_bool{pres = Pres, value = Value}, _) ->
    {<<"bool">>, line(Pres), column(Pres), Value};
node(#yamerl_null{pres = Pres}, _) ->
    {<<"null">>, line(Pres), column(Pres), nil};
node(Node, _) ->
    {<<"unsupported">>, line(Node), column(Node), <<"unsupported YAML node">>}.

first_error([#yamerl_parsing_error{type = error} = Error | _]) ->
    parsing_error(Error);
first_error([_ | Rest]) ->
    first_error(Rest);
first_error([]) ->
    {yaml_error, 1, 1, <<"YAML parsing failed">>}.

parsing_error(#yamerl_parsing_error{text = Text, line = Line, column = Column}) ->
    {yaml_error, position(Line), position(Column), error_message(Text)}.

error_message(Text) when is_list(Text); is_binary(Text) ->
    case unicode:characters_to_binary(Text) of
        Binary when is_binary(Binary) -> Binary;
        _ -> <<"YAML parsing failed">>
    end;
error_message(_) ->
    <<"YAML parsing failed">>.

line(#yamerl_map{pres = Pres}) -> line(Pres);
line(#yamerl_seq{pres = Pres}) -> line(Pres);
line(#yamerl_str{pres = Pres}) -> line(Pres);
line(#yamerl_int{pres = Pres}) -> line(Pres);
line(#yamerl_float{pres = Pres}) -> line(Pres);
line(#yamerl_bool{pres = Pres}) -> line(Pres);
line(#yamerl_null{pres = Pres}) -> line(Pres);
line(Pres) when is_list(Pres) -> position(proplists:get_value(line, Pres, 1));
line(Node) -> position(yamerl_constr:node_line(Node)).

column(#yamerl_map{pres = Pres}) -> column(Pres);
column(#yamerl_seq{pres = Pres}) -> column(Pres);
column(#yamerl_str{pres = Pres}) -> column(Pres);
column(#yamerl_int{pres = Pres}) -> column(Pres);
column(#yamerl_float{pres = Pres}) -> column(Pres);
column(#yamerl_bool{pres = Pres}) -> column(Pres);
column(#yamerl_null{pres = Pres}) -> column(Pres);
column(Pres) when is_list(Pres) -> position(proplists:get_value(column, Pres, 1));
column(Node) -> position(yamerl_constr:node_column(Node)).

position(Value) when is_integer(Value), Value > 0 -> Value;
position(_) -> 1.
