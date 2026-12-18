%% SQLite for lyn-gleam: a pool of connections, each one a small C program
%% (priv/sqlite/lyn_sqlite_port.c) that talks over stdin and stdout.
%%
%% A request borrows a connection for one statement, or for a whole transaction
%% (pin/0 … unpin/0). If the borrower dies, its connection is closed, which undoes
%% an open transaction.
-module(lyn_sqlite_ffi).
-export([open/1, close/0, is_open/0, run/2, script/1, pin/0, unpin/0, build_driver/0]).

-define(POOL, lyn_sqlite_pool).
-define(MAX_CONNECTIONS, 8).
-define(BORROW_MS, 15000).
-define(QUERY_MS, 30000).
-define(PINNED, lyn_sqlite_pinned).

%% ---------------------------------------------------------------------------
%% Opening and closing
%% ---------------------------------------------------------------------------

open(Path) ->
    close(),
    case build_driver() of
        {error, _} = E -> E;
        {ok, Exe} ->
            case in_memory(Path) of
                true -> ok;
                false -> _ = filelib:ensure_dir(unicode:characters_to_list(Path))
            end,
            Me = self(),
            {Pid, Mon} = spawn_monitor(fun() -> pool_init(Me, Exe, Path) end),
            receive
                {Pid, ready} -> erlang:demonitor(Mon, [flush]), {ok, nil};
                {Pid, {error, Why}} -> erlang:demonitor(Mon, [flush]), {error, Why};
                {'DOWN', Mon, process, Pid, Why} ->
                    {error, text("SQLite could not start: ~p", [Why])}
            end
    end.

close() ->
    case whereis(?POOL) of
        undefined -> nil;
        Pid ->
            Mon = erlang:monitor(process, Pid),
            Pid ! stop,
            receive {'DOWN', Mon, process, Pid, _} -> nil
            after 5000 -> erlang:demonitor(Mon, [flush]), exit(Pid, kill), nil
            end
    end.

is_open() -> whereis(?POOL) =/= undefined.

in_memory(<<":memory:">>) -> true;
in_memory(<<>>) -> true;
in_memory(_) -> false.

%% ---------------------------------------------------------------------------
%% Statements. Values are lyn/json's JVal: {j_str, B}, {j_int, I}, {j_float, F},
%% {j_bool, B}, j_null.
%% ---------------------------------------------------------------------------

run(Sql, Params) ->
    case encode_params(Params, []) of
        {error, _} = E -> E;
        {ok, Bin} ->
            Frame = [<<3, (byte_size(Sql)):32>>, Sql, <<(length(Params)):32>>, Bin],
            with_connection(fun(Conn) -> ask(Conn, Frame) end)
    end.

%% Several statements, without parameters
script(Sql) ->
    with_connection(fun(Conn) -> ask(Conn, [<<2, (byte_size(Sql)):32>>, Sql]) end).

with_connection(Fun) ->
    case erlang:get(?PINNED) of
        undefined ->
            case borrow() of
                {ok, Conn} ->
                    try Fun(Conn) after give_back(Conn) end;
                E -> E
            end;
        Conn -> Fun(Conn)
    end.

pin() ->
    case erlang:get(?PINNED) of
        undefined ->
            case borrow() of
                {ok, Conn} -> erlang:put(?PINNED, Conn), {ok, nil};
                E -> E
            end;
        _ -> {error, <<"This process already holds a connection">>}
    end.

unpin() ->
    case erlang:erase(?PINNED) of
        undefined -> nil;
        Conn -> give_back(Conn), nil
    end.

borrow() ->
    case whereis(?POOL) of
        undefined -> {error, <<"Database not connected">>};
        Pool ->
            Ref = erlang:monitor(process, Pool),
            Pool ! {borrow, self(), Ref},
            receive
                {Ref, Answer} -> erlang:demonitor(Ref, [flush]), Answer;
                {'DOWN', Ref, process, _, _} -> {error, <<"Database closed">>}
            after ?BORROW_MS ->
                Pool ! {forget, self(), Ref},
                erlang:demonitor(Ref, [flush]),
                %% The connection may have been handed over in this very moment.
                receive {Ref, {ok, Conn}} -> give_back(Conn) after 0 -> ok end,
                {error, <<"All database connections are busy">>}
            end
    end.

give_back(Conn) ->
    case whereis(?POOL) of
        undefined -> ok;
        Pool -> Pool ! {give_back, self(), Conn}, ok
    end.

ask(Conn, Frame) ->
    Ref = erlang:monitor(process, Conn),
    Conn ! {ask, self(), Ref, Frame},
    receive
        {Ref, Answer} -> erlang:demonitor(Ref, [flush]), Answer;
        {'DOWN', Ref, process, _, _} -> {error, <<"The database connection was lost">>}
    after ?QUERY_MS ->
        erlang:demonitor(Ref, [flush]),
        exit(Conn, kill),
        {error, <<"SQLite query timeout">>}
    end.

encode_params([], Acc) -> {ok, lists:reverse(Acc)};
encode_params([V | Rest], Acc) ->
    case V of
        j_null -> encode_params(Rest, [<<0>> | Acc]);
        {j_bool, true} -> encode_params(Rest, [<<1, 1:64>> | Acc]);
        {j_bool, false} -> encode_params(Rest, [<<1, 0:64>> | Acc]);
        {j_int, I} when I >= -16#8000000000000000, I =< 16#7FFFFFFFFFFFFFFF ->
            encode_params(Rest, [<<1, I:64/signed>> | Acc]);
        {j_int, _} -> {error, <<"Number too large for the database">>};
        {j_float, F} -> encode_params(Rest, [<<2, F:64/float>> | Acc]);
        {j_str, S} -> encode_params(Rest, [[<<3, (byte_size(S)):32>>, S] | Acc]);
        _ -> {error, <<"A list or an object can't be a database value: encode it as JSON text first">>}
    end.

%% ---------------------------------------------------------------------------
%% The pool
%% ---------------------------------------------------------------------------

pool_init(Parent, Exe, Path) ->
    process_flag(trap_exit, true),
    case connect(Exe, Path) of
        {ok, Conn} ->
            true = register(?POOL, self()),
            Parent ! {self(), ready},
            Max = case in_memory(Path) of true -> 1; false -> ?MAX_CONNECTIONS end,
            pool(#{exe => Exe, path => Path, max => Max, idle => [Conn], busy => #{}, queue => queue:new()});
        {error, Why} ->
            Parent ! {self(), {error, Why}}
    end.

pool(S = #{idle := Idle, busy := Busy, queue := Q}) ->
    receive
        {borrow, Pid, Ref} ->
            pool(serve(S#{queue := queue:in({Pid, Ref}, Q)}));
        {forget, Pid, Ref} ->
            pool(S#{queue := queue:delete({Pid, Ref}, Q)});
        {give_back, Pid, Conn} ->
            case Busy of
                #{Conn := {Pid, Mon}} ->
                    erlang:demonitor(Mon, [flush]),
                    pool(serve(S#{idle := [Conn | Idle], busy := maps:remove(Conn, Busy)}));
                _ -> pool(S)
            end;
        {'DOWN', Mon, process, Pid, _} ->
            %% A borrower died: its transaction must not go on in other hands.
            case [C || {C, {P, M}} <- maps:to_list(Busy), P =:= Pid, M =:= Mon] of
                [Conn] ->
                    Conn ! {reset, self()},
                    receive
                        {Conn, reset} -> pool(serve(S#{idle := [Conn | Idle], busy := maps:remove(Conn, Busy)}));
                        {'EXIT', Conn, _} -> pool(serve(S#{busy := maps:remove(Conn, Busy)}))
                    end;
                _ -> pool(S)
            end;
        {'EXIT', Conn, _} ->
            case maps:take(Conn, Busy) of
                {{_, Mon}, Rest} ->
                    erlang:demonitor(Mon, [flush]),
                    pool(serve(S#{busy := Rest}));
                error -> pool(serve(S#{idle := lists:delete(Conn, Idle)}))
            end;
        stop ->
            All = Idle ++ maps:keys(Busy),
            lists:foreach(fun(C) -> C ! stop end, All),
            lists:foreach(fun(C) -> receive {'EXIT', C, _} -> ok after 2000 -> exit(C, kill) end end, All)
    end.

serve(S = #{idle := Idle, busy := Busy, queue := Q, max := Max, exe := Exe, path := Path}) ->
    case queue:out(Q) of
        {empty, _} -> S;
        {{value, {Pid, Ref}}, Rest} ->
            case Idle of
                [Conn | More] ->
                    Pid ! {Ref, {ok, Conn}},
                    Mon = erlang:monitor(process, Pid),
                    serve(S#{idle := More, busy := Busy#{Conn => {Pid, Mon}}, queue := Rest});
                [] when map_size(Busy) < Max ->
                    case connect(Exe, Path) of
                        {ok, Conn} -> serve(S#{idle := [Conn]});
                        {error, _} = E -> Pid ! {Ref, E}, serve(S#{queue := Rest})
                    end;
                [] -> S
            end
    end.

%% ---------------------------------------------------------------------------
%% One connection
%% ---------------------------------------------------------------------------

connect(Exe, Path) ->
    Me = self(),
    Pid = spawn_link(fun() -> conn_init(Me, Exe, Path) end),
    receive
        {Pid, ready} -> {ok, Pid};
        {Pid, {error, Why}} -> receive {'EXIT', Pid, _} -> ok end, {error, Why};
        {'EXIT', Pid, Why} -> {error, text("SQLite could not start: ~p", [Why])}
    end.

conn_init(Pool, Exe, Path) ->
    Port = open_port({spawn_executable, Exe}, [binary, {packet, 4}, exit_status, use_stdio]),
    Wal = case in_memory(Path) of true -> 0; false -> 1 end,
    true = port_command(Port, [<<1, (byte_size(Path)):32>>, Path, <<Wal>>]),
    case answer(Port) of
        {ok, _} -> Pool ! {self(), ready}, conn(Port);
        {error, Why} -> Pool ! {self(), {error, Why}}
    end.

conn(Port) ->
    receive
        {ask, From, Ref, Frame} ->
            true = port_command(Port, Frame),
            From ! {Ref, answer(Port)},
            conn(Port);
        {reset, Pool} ->
            %% Fails when no transaction is open, which is fine.
            Sql = <<"ROLLBACK">>,
            true = port_command(Port, [<<3, (byte_size(Sql)):32>>, Sql, <<0:32>>]),
            _ = answer(Port),
            Pool ! {self(), reset},
            conn(Port);
        {Port, {exit_status, _}} -> ok;
        stop -> try port_close(Port) catch error:_ -> ok end
    end.

answer(Port) ->
    receive
        {Port, {data, <<0, Cols:32, Rest/binary>>}} ->
            {Names, <<Count:32, R2/binary>>} = names(Cols, Rest, []),
            {Rows, <<Changes:64/signed, Last:64/signed>>} = rows(Count, Names, R2, []),
            {ok, {Rows, Changes, Last}};
        {Port, {data, <<1, _:32, Len:32, Msg:Len/binary, _/binary>>}} -> {error, Msg};
        {Port, {exit_status, Code}} -> exit({sqlite_stopped, Code})
    end.

names(0, Rest, Acc) -> {lists:reverse(Acc), Rest};
names(N, <<L:32, Name:L/binary, Rest/binary>>, Acc) -> names(N - 1, Rest, [Name | Acc]).

rows(0, _, Rest, Acc) -> {lists:reverse(Acc), Rest};
rows(N, Names, Bin, Acc) ->
    {Cells, Rest} = cells(Names, Bin, []),
    rows(N - 1, Names, Rest, [{j_obj, Cells} | Acc]).

%% Two columns of one name (a join): the last one counts, in the first one's place.
cells([], Rest, Acc) -> {lists:reverse(Acc), Rest};
cells([Name | More], Bin, Acc) ->
    {V, Rest} = value(Bin),
    Acc2 = case lists:keymember(Name, 1, Acc) of
        true -> lists:keyreplace(Name, 1, Acc, {Name, V});
        false -> [{Name, V} | Acc]
    end,
    cells(More, Rest, Acc2).

value(<<0, R/binary>>) -> {j_null, R};
value(<<1, I:64/signed, R/binary>>) -> {{j_int, I}, R};
value(<<2, F:64/float, R/binary>>) -> {{j_float, F}, R};
value(<<2, _:64, R/binary>>) -> {j_null, R};
value(<<3, L:32, T:L/binary, R/binary>>) -> {{j_str, valid_text(T)}, R};
value(<<4, L:32, B:L/binary, R/binary>>) ->
    %% A blob arrives as text when it is text, else as base64.
    case unicode:characters_to_binary(B) of
        B -> {{j_str, B}, R};
        _ -> {{j_str, base64:encode(B)}, R}
    end.

valid_text(T) ->
    case unicode:characters_to_binary(T) of
        T -> T;
        _ -> unicode:characters_to_binary(T, latin1)
    end.

%% ---------------------------------------------------------------------------
%% The driver program: compiled once, again when its source changes
%% ---------------------------------------------------------------------------

build_driver() ->
    case os:getenv("LYN_SQLITE_PORT") of
        P when is_list(P), P =/= "" ->
            case filelib:is_regular(P) of
                true -> {ok, P};
                false -> {error, text("LYN_SQLITE_PORT names ~ts, which doesn't exist", [P])}
            end;
        _ ->
            Dir = filename:join(binary_to_list(lyn_beam_ffi:priv_dir()), "sqlite"),
            Src = filename:join(Dir, "lyn_sqlite_port.c"),
            Exe = filename:join(Dir, "lyn_sqlite_port"),
            case up_to_date(Src, Exe) of
                true -> {ok, Exe};
                false -> compile(Src, Exe)
            end
    end.

up_to_date(Src, Exe) ->
    filelib:is_regular(Exe) andalso filelib:last_modified(Exe) >= filelib:last_modified(Src).

compile(Src, Exe) ->
    Cc = lists:search(fun(C) -> C =/= false end, [os:find_executable(N) || N <- ["cc", "gcc", "clang"]]),
    case Cc of
        false ->
            {error, <<"SQLite needs a C compiler once, to build its driver: install cc and the SQLite headers (Debian: gcc libsqlite3-dev), or set LYN_SQLITE_PORT to a built driver">>};
        {value, Bin} ->
            Tmp = Exe ++ "." ++ os:getpid() ++ "." ++ integer_to_list(erlang:unique_integer([positive])),
            Port = open_port({spawn_executable, Bin},
                [{args, ["-O2", "-o", Tmp, Src, "-lsqlite3"]}, binary, exit_status, stderr_to_stdout, use_stdio]),
            case collect(Port, <<>>) of
                {0, _} ->
                    case file:rename(Tmp, Exe) of
                        ok -> {ok, Exe};
                        {error, R} -> _ = file:delete(Tmp), {error, text("SQLite driver: ~p", [R])}
                    end;
                {_, Out} ->
                    _ = file:delete(Tmp),
                    {error, <<"The SQLite driver didn't compile (are the SQLite headers installed? Debian: libsqlite3-dev):\n", Out/binary>>}
            end
    end.

collect(Port, Acc) ->
    receive
        {Port, {data, D}} -> collect(Port, <<Acc/binary, D/binary>>);
        {Port, {exit_status, C}} -> {C, Acc}
    end.

text(Format, Args) -> unicode:characters_to_binary(io_lib:format(Format, Args)).
