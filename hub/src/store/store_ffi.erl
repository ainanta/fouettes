%% NOTE: FFI boundary: filesystem, hashing and crash-test support only; all SQL
%% goes through sqlight. FFI 边界：只做文件、哈希与崩溃测试支持；SQL 一律走 sqlight。
%% NOTE: Gleam mapping: Result is {ok, V}/{error, ReasonBin}; Nil is the atom
%% nil. Gleam 映射：Result 为 {ok, V}/{error, ReasonBin}；Nil 即原子 nil。
-module(store_ffi).

-export([
    list_sql_files/1,
    read_file/1,
    write_file/2,
    append_file/2,
    delete_file/1,
    copy_files/2,
    sha256/1,
    sha256_hex/1,
    make_temp_dir/1,
    remove_recursive/1,
    priv_dir/1,
    crash_insert/2
]).

%% Summary: list *.sql regular files under Dir, sorted by path.
%% 列出目录下 *.sql 常规文件，按路径排序。
list_sql_files(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} ->
            Paths = [filename:join(Dir, N) || N <- Names],
            Files = [
                iolist_to_binary(P)
             || P <- Paths,
                iolist_to_binary(filename:extension(P)) =:= <<".sql">>,
                filelib:is_regular(P)
            ],
            {ok, lists:sort(Files)};
        {error, Reason} ->
            {error, atom_to_binary(Reason, utf8)}
    end.

read_file(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> {ok, Bin};
        {error, Reason} -> {error, atom_to_binary(Reason, utf8)}
    end.

write_file(Path, Content) ->
    case file:write_file(Path, Content) of
        ok -> {ok, nil};
        {error, Reason} -> {error, atom_to_binary(Reason, utf8)}
    end.

append_file(Path, Content) ->
    case file:open(Path, [append, binary]) of
        {ok, Fd} ->
            Result = file:write(Fd, Content),
            ok = file:close(Fd),
            case Result of
                ok -> {ok, nil};
                {error, Reason} -> {error, atom_to_binary(Reason, utf8)}
            end;
        {error, Reason} ->
            {error, atom_to_binary(Reason, utf8)}
    end.

delete_file(Path) ->
    case file:delete(Path) of
        ok -> {ok, nil};
        {error, Reason} -> {error, atom_to_binary(Reason, utf8)}
    end.

%% Summary: copy every regular file from SrcDir into DstDir (flat, created).
%% 将源目录全部常规文件平铺复制到目标目录（自动创建）。
copy_files(SrcDir, DstDir) ->
    case file:list_dir(SrcDir) of
        {ok, Names} ->
            ok = file:make_dir(DstDir),
            lists:foreach(
                fun(N) ->
                    Src = filename:join(SrcDir, N),
                    case filelib:is_regular(Src) of
                        true -> {ok, _} = file:copy(Src, filename:join(DstDir, N));
                        false -> ok
                    end
                end,
                Names
            ),
            {ok, nil};
        {error, Reason} ->
            {error, atom_to_binary(Reason, utf8)}
    end.

%% Summary: raw 32-byte SHA-256 digest of the given bytes. 计算字节串的 32 字节原始 SHA-256 摘要。
sha256(Bin) ->
    crypto:hash(sha256, Bin).

%% Summary: lowercase hex SHA-256 of the given bytes. 计算字节串的 SHA-256，小写十六进制。
sha256_hex(Bin) ->
    iolist_to_binary(string:lowercase(binary:encode_hex(crypto:hash(sha256, Bin)))).

%% Summary: create a unique empty directory under the OS temp dir; test support.
%% 在系统临时目录下创建唯一空目录；测试支持。
%% NOTE: unique_integer is only unique per VM, so eexist retries cover
%% collisions with leftovers from earlier runs. unique_integer 只在单 VM 内唯一，
%% 因此对 eexist 重试以避开历史运行残留。
make_temp_dir(Prefix) ->
    Tmp = os:getenv("TMPDIR", "/tmp"),
    make_temp_dir(Tmp, Prefix, 100).

make_temp_dir(_Tmp, _Prefix, 0) ->
    error(temp_dir_exhausted);
make_temp_dir(Tmp, Prefix, Retries) ->
    Unique = integer_to_binary(erlang:unique_integer([positive])),
    Path = filename:join(Tmp, <<Prefix/binary, "-", Unique/binary>>),
    case file:make_dir(Path) of
        ok -> iolist_to_binary(Path);
        {error, eexist} -> make_temp_dir(Tmp, Prefix, Retries - 1);
        {error, Reason} -> error(Reason)
    end.

remove_recursive(Path) ->
    _ = file:del_dir_r(Path),
    nil.

priv_dir(AppName) ->
    App = binary_to_existing_atom(AppName, utf8),
    case code:priv_dir(App) of
        {error, Reason} -> {error, atom_to_binary(Reason, utf8)};
        Dir -> {ok, iolist_to_binary(Dir)}
    end.

%% Summary: test support. Commit Sql in a fresh connection, then die WITHOUT
%% closing it, simulating a process crash; WAL must keep the committed row.
%% 测试支持：在新连接中提交语句后不关连接直接退出，模拟进程崩溃；WAL 须保住已提交行。
%% WARN: the child crashes on purpose; do not reuse outside tests.
%% 子进程故意崩溃；测试之外禁止复用。
crash_insert(Path, Sql) ->
    Parent = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        {ok, Db} = esqlite3:open(binary_to_list(Path)),
        ok = esqlite3:exec(Db, <<"PRAGMA journal_mode=WAL">>),
        ok = esqlite3:exec(Db, Sql),
        Parent ! committed,
        exit(simulated_crash)
    end),
    case wait_committed() of
        ok ->
            receive
                {'DOWN', Ref, process, Pid, simulated_crash} ->
                    {ok, nil};
                {'DOWN', Ref, process, Pid, Reason} ->
                    {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
            after 5000 ->
                {error, <<"crash_timeout">>}
            end;
        Error ->
            Error
    end.

wait_committed() ->
    receive
        committed -> ok
    after 5000 ->
        {error, <<"commit_timeout">>}
    end.
