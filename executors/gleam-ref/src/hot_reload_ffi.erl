%% NOTE: all dynamic code operations are serialized by the owning executor process; no business state is stored here. 所有动态代码操作由所属 executor 进程串行执行；此边界不保存业务状态。
-module(hot_reload_ffi).

-include_lib("kernel/include/file.hrl").

-export([
    prepare_stdio/0,
    plain_arguments/0,
    read_frame/1,
    write_frame/1,
    scan_directory/1,
    compile_source/3,
    load_module/2,
    remove_module/1,
    module_is_unloaded/1,
    module_descriptors/1,
    invoke_module/2
]).

-define(MAX_MODULE_BYTES, 1048576).
-define(MAX_MODULES, 128).
-define(COMPILE_TIMEOUT_MS, 30000).

prepare_stdio() ->
    case io:setopts(standard_io, [binary, {encoding, latin1}]) of
        ok -> {ok, nil};
        {error, _} -> {error, <<"standard IO binary mode cannot be configured">>}
    end.

plain_arguments() ->
    Arguments = init:get_plain_arguments(),
    Filtered = case Arguments of
        [[$- | _] | _] -> Arguments;
        [_Script | Rest] -> Rest;
        [] -> []
    end,
    [unicode:characters_to_binary(Argument) || Argument <- Filtered].

read_frame(MaxBody) ->
    case read_exact(4) of
        {ok, <<Length:32/big>>} when Length =< MaxBody ->
            read_exact(Length);
        {ok, <<_:32/big>>} ->
            {error, frame_too_large};
        {error, _} = Error ->
            Error
    end.

read_exact(0) ->
    {ok, <<>>};
read_exact(Length) ->
    read_exact(Length, <<>>).

read_exact(Length, Acc) when byte_size(Acc) =:= Length ->
    {ok, Acc};
read_exact(Length, Acc) ->
    Remaining = Length - byte_size(Acc),
    case file:read(standard_io, Remaining) of
        {ok, Data} when is_binary(Data), byte_size(Data) > 0 ->
            read_exact(Length, <<Acc/binary, Data/binary>>);
        {ok, _} ->
            {error, truncated};
        eof when Acc =:= <<>> ->
            {error, eof};
        eof ->
            {error, truncated};
        {error, _} ->
            {error, read_failed}
    end.

write_frame(Body) when byte_size(Body) =< ?MAX_MODULE_BYTES ->
    Length = byte_size(Body),
    case file:write(standard_io, [<<Length:32/big>>, Body]) of
        ok -> {ok, nil};
        {error, _} -> {error, write_failed}
    end;
write_frame(_) ->
    {error, frame_too_large}.

scan_directory(Directory) ->
    case file:list_dir(Directory) of
        {ok, Names} ->
            Candidates = lists:sort([Name || Name <- Names, is_candidate(Name)]),
            case length(Candidates) =< ?MAX_MODULES of
                true -> read_sources(Directory, Candidates, []);
                false -> {error, {<<"directory">>, <<"too many module files">>}}
            end;
        {error, _} ->
            {error, {<<"directory">>, <<"module directory cannot be listed">>}}
    end.

is_candidate(Name) ->
    Extension = filename:extension(Name),
    Extension =:= <<".gleam">> orelse Extension =:= <<".beam">>
        orelse Extension =:= ".gleam" orelse Extension =:= ".beam".

read_sources(_Directory, [], Acc) ->
    {ok, lists:reverse(Acc)};
read_sources(Directory, [FileName | Rest], Acc) ->
    Path = filename:join(Directory, FileName),
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular, size = Size}} when Size =< ?MAX_MODULE_BYTES ->
            case file:read_file(Path) of
                {ok, Content} ->
                    Module = safe_unicode(filename:rootname(FileName)),
                    Extension = safe_unicode(filename:extension(FileName)),
                    Digest = crypto:hash(sha256, Content),
                    Source = {module_source, Module, Extension, Digest, Content},
                    read_sources(Directory, Rest, [Source | Acc]);
                {error, _} ->
                    {error, {module_name(FileName), <<"module file cannot be read">>}}
            end;
        {ok, #file_info{type = regular}} ->
            {error, {module_name(FileName), <<"module file exceeds size limit">>}};
        {ok, _} ->
            {error, {module_name(FileName), <<"module file must be a regular non-link file">>}};
        {error, _} ->
            {error, {module_name(FileName), <<"module file metadata cannot be read">>}}
    end.

module_name(FileName) ->
    safe_unicode(filename:rootname(FileName)).

safe_unicode(Characters) ->
    case unicode:characters_to_binary(Characters) of
        Text when is_binary(Text) -> Text;
        _ -> <<"invalid">>
    end.

compile_source(Directory, Module, Source) ->
    Staging = filename:join([Directory, <<".fouettes-build">>, Module]),
    SourceDirectory = filename:join(Staging, <<"src">>),
    Beam = filename:join([
        Staging, <<"build">>, <<"dev">>, <<"erlang">>,
        <<"fouettes_hot_plugin">>, <<"ebin">>, <<Module/binary, ".beam">>
    ]),
    _ = file:del_dir_r(Staging),
    case file:make_dir(filename:join(Directory, <<".fouettes-build">>)) of
        ok -> compile_in_staging(Staging, SourceDirectory, Module, Source, Beam);
        {error, eexist} -> compile_in_staging(Staging, SourceDirectory, Module, Source, Beam);
        {error, _} -> {error, <<"compilation workspace cannot be created">>}
    end.

compile_in_staging(Staging, SourceDirectory, Module, Source, Beam) ->
    case filelib:ensure_dir(filename:join(SourceDirectory, <<"placeholder">>)) of
        ok ->
            Manifest = <<
                "name = \"fouettes_hot_plugin\"\n"
                "version = \"1.0.0\"\n"
                "target = \"erlang\"\n\n"
                "[dependencies]\n\n"
                "[dev_dependencies]\n"
            >>,
            case write_source_files(Staging, SourceDirectory, Module, Source, Manifest) of
                ok -> run_compiler(Staging, Beam);
                {error, _} = Error -> Error
            end;
        {error, _} ->
            {error, <<"compilation workspace cannot be created">>}
    end.

write_source_files(Staging, SourceDirectory, Module, Source, Manifest) ->
    case file:write_file(filename:join(Staging, <<"gleam.toml">>), Manifest) of
        ok ->
            case file:write_file(filename:join(SourceDirectory, <<Module/binary, ".gleam">>), Source) of
                ok -> ok;
                {error, _} -> {error, <<"source cannot be staged">>}
            end;
        {error, _} ->
            {error, <<"compilation manifest cannot be staged">>}
    end.

run_compiler(Staging, Beam) ->
    case os:find_executable("gleam") of
        false ->
            {error, <<"Gleam compiler is unavailable">>};
        Executable ->
            Port = open_port({spawn_executable, Executable}, [
                {args, ["build", "--target", "erlang", "--no-print-progress"]},
                {cd, Staging},
                binary,
                exit_status,
                stderr_to_stdout
            ]),
            Deadline = erlang:monotonic_time(millisecond) + ?COMPILE_TIMEOUT_MS,
            Result = await_compiler(Port, Beam, Deadline),
            _ = file:del_dir_r(Staging),
            Result
    end.

await_compiler(Port, Beam, Deadline) ->
    Timeout = erlang:max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, _Output}} ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true ->
                    _ = port_close(Port),
                    {error, <<"source compilation timed out">>};
                false ->
                    await_compiler(Port, Beam, Deadline)
            end;
        {Port, {exit_status, 0}} ->
            case file:read_file(Beam) of
                {ok, Binary} -> {ok, Binary};
                {error, _} -> {error, <<"compiled module binary is unavailable">>}
            end;
        {Port, {exit_status, _}} ->
            {error, <<"source compilation failed">>}
    after Timeout ->
        _ = port_close(Port),
        {error, <<"source compilation timed out">>}
    end.

load_module(ModuleName, Beam) ->
    Module = binary_to_atom(ModuleName, utf8),
    case code:soft_purge(Module) of
        true ->
            case code:load_binary(Module, "executor_hot_reload", Beam) of
                {module, Module} -> {ok, nil};
                {error, on_load} -> {error, <<"module on_load failed">>};
                {error, _} -> {error, <<"module binary was rejected">>}
            end;
        false ->
            {error, <<"previous module code is still in use">>}
    end.

remove_module(ModuleName) ->
    Module = binary_to_existing_atom(ModuleName, utf8),
    _ = code:delete(Module),
    _ = code:purge(Module),
    {ok, nil}.

module_is_unloaded(ModuleName) ->
    Module = binary_to_atom(ModuleName, utf8),
    code:which(Module) =:= non_existing.

module_descriptors(ModuleName) ->
    Module = binary_to_existing_atom(ModuleName, utf8),
    try Module:verbs() of
        Descriptors when is_list(Descriptors), length(Descriptors) =< ?MAX_MODULES ->
            case valid_descriptors(Descriptors) of
                true -> {ok, Descriptors};
                false -> {error, <<"module descriptors have an invalid shape">>}
            end;
        _ ->
            {error, <<"module descriptor limit exceeded">>}
    catch
        _:_ -> {error, <<"module verbs/0 is unavailable">>}
    end.

valid_descriptors([]) ->
    false;
valid_descriptors(Descriptors) ->
    lists:all(fun
        ({Verb, Inverse}) when is_binary(Verb), is_binary(Inverse),
            byte_size(Verb) =< 256, byte_size(Inverse) =< 256 -> true;
        (_) -> false
    end, Descriptors).

invoke_module(ModuleName, Invoke) ->
    Module = binary_to_existing_atom(ModuleName, utf8),
    {invoke_message, IntentId, Verb, Target, Args, Deadline} = Invoke,
    try Module:invoke(Verb, Target, Args, Deadline, IntentId) of
        {ok, Output} when is_binary(Output) ->
            {ok, Output};
        {error, {Code, Message}} when is_binary(Code), byte_size(Code) > 0,
            is_binary(Message) ->
            {error, {Code, Message}};
        _ ->
            {error, {<<"plugin_invoke_failed">>, <<"external module returned an invalid result">>}}
    catch
        _:_ ->
            {error, {<<"plugin_invoke_failed">>, <<"external module invocation failed">>}}
    end.
