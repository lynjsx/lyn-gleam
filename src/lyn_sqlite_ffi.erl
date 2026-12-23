%% SQLite for lyn-gleam: a pool of connections, each one a small C program
%% (priv/sqlite/lyn_sqlite_port.c) that talks over stdin and stdout.
%%
%% A request borrows a connection for one statement, or for a whole transaction
%% (pin/0 … unpin/0). If the borrower dies, its connection is closed, which undoes
%% an open transaction.
-module(lyn_sqlite_ffi).
-export([open/1, open_once/1, close/0, is_open/0, run/2, read/3, script/1, typed/1, pin/0, unpin/0, build_driver/0]).

-include_lib("kernel/include/file.hrl").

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

%% Several requests may be the first one at once: only one of them opens it.
open_once(Path) ->
    global:trans({?POOL, self()}, fun() ->
        case is_open() of true -> {ok, nil}; false -> open(Path) end
    end, [node()]).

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
            Frame = query_frame(Sql, length(Params), Bin),
            with_connection(fun(Conn) -> ask(Conn, Frame) end)
    end.

%% The driver itself stops a statement that takes too long, and the connection goes on.
query_frame(Sql, Count, Params) ->
    [<<3, ?QUERY_MS:32, (byte_size(Sql)):32>>, Sql, <<Count:32>>, Params].

%% One statement that only reads: SQLite refuses it when it writes. Gives the first Keep rows, how many there were
%% ({ok, {Rows, Count, 0}}), and stops after Ms.
read(Sql, Keep, Ms) ->
    with_connection(fun(Conn) -> ask(Conn, [<<5, Keep:32, Ms:32, (byte_size(Sql)):32>>, Sql], fun shown/1) end).

%% Several statements, without parameters: a migration, which takes as long as it needs (a large table's index does)
script(Sql) ->
    with_connection(fun(Conn) -> ask(Conn, [<<2, (byte_size(Sql)):32>>, Sql], fun bytes_as_text/1, infinity) end).

%% SQL that somebody typed: {ok, {Changes, LeftOpen}}. A transaction that it leaves open is rolled back before anybody else
%% gets the connection: what the app writes next would be part of it, and never be stored.
typed(Sql) ->
    Mine = erlang:get(?PINNED) =:= undefined,
    with_connection(fun(Conn) ->
        Answer = ask(Conn, query_frame(Sql, 0, [])),
        %% (it fails when none is open)
        Open = Mine andalso element(1, ask(Conn, query_frame(<<"ROLLBACK">>, 0, []))) =:= ok,
        case Answer of
            {ok, {_, Changes, _}} -> {ok, {Changes, Open}};
            {error, _} -> Answer
        end
    end).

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

ask(Conn, Frame) -> ask(Conn, Frame, fun bytes_as_text/1).

ask(Conn, Frame, Blob) -> ask(Conn, Frame, Blob, ?QUERY_MS + 5000).

ask(Conn, Frame, Blob, Ms) ->
    Ref = erlang:monitor(process, Conn),
    Conn ! {ask, self(), Ref, Frame, Blob},
    receive
        {Ref, Answer} -> erlang:demonitor(Ref, [flush]), Answer;
        {'DOWN', Ref, process, _, _} -> {error, <<"The database connection was lost">>}
    after Ms ->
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
%%
%% `of_file` says which file each connection is to. When another one has the database's name (a backup that was put back,
%% while the server runs), the connections to the old one are closed first: what they'd write would be in no file.
%% ---------------------------------------------------------------------------

pool_init(Parent, Exe, Path) ->
    process_flag(trap_exit, true),
    case connect(Exe, Path) of
        {ok, Conn, File} ->
            true = register(?POOL, self()),
            Parent ! {self(), ready},
            Max = case in_memory(Path) of true -> 1; false -> ?MAX_CONNECTIONS end,
            pool(#{exe => Exe, path => Path, max => Max, idle => [Conn], busy => #{}, of_file => #{Conn => File}, queue => queue:new()});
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
                #{Conn := {Pid, _}} -> pool(serve(returned(Conn, S)));
                _ -> pool(S)
            end;
        {'DOWN', Mon, process, Pid, _} ->
            %% A borrower died: its transaction must not go on in other hands.
            case [C || {C, {P, M}} <- maps:to_list(Busy), P =:= Pid, M =:= Mon] of
                %% (it may still be at a long statement: the others don't wait for that)
                [Conn] ->
                    Conn ! {reset, self()},
                    pool(S#{busy := Busy#{Conn := {reset, Mon}}});
                _ -> pool(S)
            end;
        {Conn, reset} ->
            case Busy of
                #{Conn := {reset, _}} -> pool(serve(returned(Conn, S)));
                _ -> pool(S)
            end;
        {Conn, damaged} ->
            %% (what the others have read may be of before or after the damage: they end too, those at work when they are given back)
            lists:foreach(fun(C) -> C ! stop end, Idle),
            S1 = lists:foldl(fun without/2, S, [Conn | Idle]),
            pool(serve(S1#{of_file := maps:map(fun(_, _) -> last_use end, maps:get(of_file, S1))}));
        {'EXIT', Conn, _} -> pool(serve(without(Conn, S)));
        stop ->
            All = Idle ++ maps:keys(Busy),
            lists:foreach(fun(C) -> C ! stop end, All),
            lists:foreach(fun(C) -> receive {'EXIT', C, _} -> ok after 2000 -> exit(C, kill) end end, All)
    end.

returned(Conn, S = #{idle := Idle, busy := Busy, of_file := Files}) ->
    case Files of
        #{Conn := last_use} -> Conn ! stop, without(Conn, S);
        _ ->
            {{_, Mon}, Rest} = maps:take(Conn, Busy),
            erlang:demonitor(Mon, [flush]),
            S#{idle := [Conn | Idle], busy := Rest}
    end.

%% A connection that is gone, or is about to be
without(Conn, S = #{idle := Idle, busy := Busy, of_file := Files}) ->
    case Busy of
        #{Conn := {_, Mon}} -> erlang:demonitor(Mon, [flush]);
        _ -> ok
    end,
    S#{idle := lists:delete(Conn, Idle), busy := maps:remove(Conn, Busy), of_file := maps:remove(Conn, Files)}.

serve(S = #{queue := Q, path := Path, of_file := Files}) ->
    case queue:is_empty(Q) of
        true -> S;
        false ->
            %% (as long as no other file is there, the open one goes on, also when it was deleted)
            Now = file_id(Path),
            case Now =/= none andalso [C || {C, File} <- maps:to_list(Files), File =/= Now, File =/= last_use] of
                [_ | _] = Old -> to_new_file(Old, S);
                _ -> hand_out(S)
            end
    end.

%% A transaction on the old file goes on to its end, and the others wait for that: the log of both has the same name
to_new_file(Old, S = #{idle := Idle, of_file := Files}) ->
    case Old -- Idle of
        [_ | _] -> S;
        [] ->
            lists:foreach(fun(C) ->
                C ! retire,
                receive {'EXIT', C, _} -> ok after 5000 -> exit(C, kill), receive {'EXIT', C, _} -> ok end end
            end, Old),
            hand_out(S#{idle := Idle -- Old, of_file := maps:without(Old, Files)})
    end.

file_id(Path) ->
    case not in_memory(Path) andalso file:read_file_info(unicode:characters_to_list(Path), [raw]) of
        {ok, #file_info{major_device = Device, inode = Inode}} -> {Device, Inode};
        _ -> none
    end.

hand_out(S = #{idle := Idle, busy := Busy, queue := Q, max := Max, exe := Exe, path := Path, of_file := Files}) ->
    case queue:out(Q) of
        {empty, _} -> S;
        {{value, {Pid, Ref}}, Rest} ->
            case Idle of
                [Conn | More] ->
                    Pid ! {Ref, {ok, Conn}},
                    Mon = erlang:monitor(process, Pid),
                    hand_out(S#{idle := More, busy := Busy#{Conn => {Pid, Mon}}, queue := Rest});
                [] when map_size(Busy) < Max ->
                    case connect(Exe, Path) of
                        {ok, Conn, File} -> hand_out(S#{idle := [Conn], of_file := Files#{Conn => File}});
                        {error, _} = E -> Pid ! {Ref, E}, hand_out(S#{queue := Rest})
                    end;
                [] -> S
            end
    end.

%% ---------------------------------------------------------------------------
%% One connection
%% ---------------------------------------------------------------------------

connect(Exe, Path) ->
    Me = self(),
    Before = file_id(Path),
    Pid = spawn_link(fun() -> conn_init(Me, Exe, Path) end),
    receive
        %% (a new database has its file only now)
        {Pid, ready} -> {ok, Pid, case Before of none -> file_id(Path); _ -> Before end};
        {Pid, {error, Why}} -> receive {'EXIT', Pid, _} -> ok end, {error, Why};
        {'EXIT', Pid, Why} -> {error, text("SQLite could not start: ~p", [Why])}
    end.

conn_init(Pool, Exe, Path) ->
    Port = open_port({spawn_executable, Exe}, [binary, {packet, 4}, exit_status, use_stdio]),
    put(in_memory, in_memory(Path)),
    Wal = case in_memory(Path) of true -> 0; false -> 1 end,
    true = port_command(Port, [<<1, (byte_size(Path)):32>>, Path, <<Wal>>]),
    case answer(Port, fun shown/1) of
        {ok, _} -> Pool ! {self(), ready}, conn(Port, Pool);
        {error, Why} -> Pool ! {self(), {error, Why}}
    end.

conn(Port, Pool) ->
    receive
        {ask, From, Ref, Frame, Blob} ->
            true = port_command(Port, Frame),
            Answer = answer(Port, Blob),
            case erase(damaged) =:= true andalso get(in_memory) =:= false of
                false -> From ! {Ref, Answer}, conn(Port, Pool);
                %% It would go on saying so when the file is good again. (The pool hears it before the borrower gives it back)
                true -> Pool ! {self(), damaged}, From ! {Ref, Answer}, port_close(Port)
            end;
        {reset, _} ->
            %% Fails when no transaction is open, which is fine.
            true = port_command(Port, query_frame(<<"ROLLBACK">>, 0, [])),
            _ = answer(Port, fun shown/1),
            Pool ! {self(), reset},
            conn(Port, Pool);
        {Port, {exit_status, _}} -> ok;
        retire ->
            %% The log on the disk (app.sqlite-wal) is empty after this: the new file must not take it for its own
            true = port_command(Port, query_frame(<<"PRAGMA wal_checkpoint(TRUNCATE)">>, 0, [])),
            _ = answer(Port, fun shown/1),
            true = port_command(Port, <<4>>),
            receive {Port, {exit_status, _}} -> ok after 2000 -> ok end;
        stop -> try port_close(Port) catch error:_ -> ok end
    end.

answer(Port, Blob) ->
    receive
        {Port, {data, <<0, Cols:32, Rest/binary>>}} ->
            {Names, <<Count:32, R2/binary>>} = names(Cols, Rest, []),
            {Rows, <<Changes:64/signed, Last:64/signed>>} = rows(Count, Names, R2, Blob, []),
            {ok, {Rows, Changes, Last}};
        {Port, {data, <<1, Code:32, Len:32, Msg:Len/binary, _/binary>>}} ->
            %% (SQLITE_CORRUPT and SQLITE_NOTADB)
            _ = (Code band 255 =:= 11 orelse Code band 255 =:= 26) andalso put(damaged, true),
            {error, Msg};
        {Port, {exit_status, Code}} -> exit({sqlite_stopped, Code})
    end.

names(0, Rest, Acc) -> {lists:reverse(Acc), Rest};
names(N, <<L:32, Name:L/binary, Rest/binary>>, Acc) -> names(N - 1, Rest, [Name | Acc]).

rows(0, _, Rest, _, Acc) -> {lists:reverse(Acc), Rest};
rows(N, Names, Bin, Blob, Acc) ->
    {Cells, Rest} = cells(Names, Bin, Blob, []),
    rows(N - 1, Names, Rest, Blob, [{j_obj, Cells} | Acc]).

%% Two columns of one name (a join): the last one counts, in the first one's place.
cells([], Rest, _, Acc) -> {lists:reverse(Acc), Rest};
cells([Name | More], Bin, Blob, Acc) ->
    {V, Rest} = value(Bin, Blob),
    Acc2 = case lists:keymember(Name, 1, Acc) of
        true -> lists:keyreplace(Name, 1, Acc, {Name, V});
        false -> [{Name, V} | Acc]
    end,
    cells(More, Rest, Blob, Acc2).

value(<<0, R/binary>>, _) -> {j_null, R};
value(<<1, I:64/signed, R/binary>>, _) -> {{j_int, I}, R};
value(<<2, F:64/float, R/binary>>, _) -> {{j_float, F}, R};
value(<<2, _:64, R/binary>>, _) -> {j_null, R};
value(<<3, L:32, T:L/binary, R/binary>>, _) -> {{j_str, valid_text(T)}, R};
value(<<4, L:32, B:L/binary, R/binary>>, Blob) -> {{j_str, Blob(B)}, R}.

%% A blob arrives in the app as text when it is text, else as base64.
bytes_as_text(B) ->
    case unicode:characters_to_binary(B) of
        B -> B;
        _ -> base64:encode(B)
    end.

%% In Studio it says that it is one.
shown(B) ->
    Size = byte_size(B),
    Start = binary:encode_hex(binary:part(B, 0, min(32, Size)), lowercase),
    More = case Size > 32 of true -> <<"...">>; false -> <<>> end,
    <<"binary, ", (integer_to_binary(Size))/binary, " bytes: 0x", Start/binary, More/binary>>.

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
            lyn_native_ffi:built("sqlite/lyn_sqlite_port", ["-lsqlite3"],
                <<"SQLite needs a C compiler once, to build its driver: install cc and the SQLite headers (Debian: gcc libsqlite3-dev), or set LYN_SQLITE_PORT to a built driver">>,
                <<"The SQLite driver didn't compile (are the SQLite headers installed? Debian: libsqlite3-dev)">>)
    end.

text(Format, Args) -> unicode:characters_to_binary(io_lib:format(Format, Args)).
