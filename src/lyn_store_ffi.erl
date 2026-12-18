%% Sessions, revoked tokens and rate limits: values with an end date, changed by one
%% process so that simultaneous requests can't undo each other's changes.
%%
%% Sessions are found by a hash of their id, so a copy of the file doesn't sign anybody
%% in. With open/1 they also live in a file and outlast a restart.
-module(lyn_store_ffi).
-export([open/1, reset/0, session_new/1, session_get/1, session_put/3, session_forget/2,
         session_rotate/2, session_end/1, remember/2, remembered/1, hit/3, hits_reset/0]).

-define(SERVER, lyn_store).
-define(TAB, lyn_store_tab).
-define(SWEEP_MS, 60000).

now_s() -> erlang:system_time(second).
life() ->
    case os:getenv("LYN_SESSION_LIFETIME") of
        false -> 43200;
        V -> try list_to_integer(V) of N when N > 0 -> N; _ -> 43200 catch _:_ -> 43200 end
    end.
key(Id) -> {s, crypto:hash(sha256, Id)}.

%% ---- called by requests

open(Path) -> call({open, unicode:characters_to_list(Path)}).
reset() -> call(reset).

session_new(Data) -> call({new, Data}).
session_put(Id, K, V) -> call({put, key(Id), K, V}).
session_forget(Id, K) -> call({forget, key(Id), K}).
session_end(Id) -> call({drop, key(Id)}).
%% A new id for the same data; the old id is dead from here on.
session_rotate(Id, Fresh) -> call({rotate, key(Id), Fresh}).

session_get(Id) ->
    ensure(),
    case ets:lookup(?TAB, key(Id)) of
        [{Key, Data, Until}] ->
            Now = now_s(),
            if Until =< Now -> {error, nil};
               true ->
                   %% Each use moves the end date; not more than once a minute.
                   case Until - Now < life() - 60 of
                       true -> whereis(?SERVER) ! {touch, Key};
                       false -> ok
                   end,
                   {ok, Data}
            end;
        [] -> {error, nil}
    end.

remember(Name, Seconds) -> call({remember, {r, Name}, Seconds}).
remembered(Name) ->
    ensure(),
    case ets:lookup(?TAB, {r, Name}) of
        [{_, _, Until}] -> Until > now_s();
        [] -> false
    end.

%% Counts a hit; returns the count and the seconds until the window ends.
hit(Name, Window, Add) ->
    ensure(),
    Now = now_s(),
    Key = {h, Name, Now div Window},
    Left = Window - Now rem Window,
    {ets:update_counter(?TAB, Key, {2, Add}, {Key, 0, Now + Left}), Left}.
hits_reset() -> ensure(), ets:match_delete(?TAB, {{h, '_', '_'}, '_', '_'}), nil.

%% ---- the process

ensure() ->
    case whereis(?SERVER) of
        undefined ->
            Me = self(),
            {Pid, Mon} = spawn_monitor(fun() ->
                try register(?SERVER, self()) of
                    true ->
                        ?TAB = ets:new(?TAB, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}]),
                        erlang:send_after(?SWEEP_MS, self(), sweep),
                        Me ! {self(), ready},
                        loop(none)
                catch error:badarg -> ok
                end
            end),
            receive
                {Pid, ready} -> erlang:demonitor(Mon, [flush]);
                %% Somebody else was faster: wait until theirs stands.
                {'DOWN', Mon, process, Pid, _} -> timer:sleep(1), ensure()
            end;
        _ ->
            case ets:whereis(?TAB) of
                undefined -> timer:sleep(1), ensure();
                _ -> ok
            end
    end.

call(Msg) ->
    ensure(),
    Ref = erlang:monitor(process, ?SERVER),
    ?SERVER ! {call, self(), Ref, Msg},
    receive
        {Ref, Answer} -> erlang:demonitor(Ref, [flush]), Answer;
        {'DOWN', Ref, process, _, Why} -> error({session_store, Why})
    end.

loop(File) ->
    receive
        {call, From, Ref, {open, Path}} ->
            close(File),
            {Answer, New} = open_file(Path),
            From ! {Ref, Answer},
            loop(New);
        {call, From, Ref, Msg} ->
            From ! {Ref, do(Msg, File)},
            loop(File);
        {touch, Key} ->
            case ets:lookup(?TAB, Key) of
                [{Key, Data, _}] -> store(File, {Key, Data, now_s() + life()});
                [] -> ok
            end,
            loop(File);
        sweep ->
            Now = now_s(),
            Old = ets:select(?TAB, [{{'$1', '_', '$2'}, [{'=<', '$2', Now}], ['$1']}]),
            lists:foreach(fun(K) -> drop(File, K) end, Old),
            erlang:send_after(?SWEEP_MS, self(), sweep),
            loop(File);
        _ -> loop(File)
    end.

do({new, Data}, File) ->
    Id = new_id(),
    store(File, {key(Id), Data, now_s() + life()}),
    Id;
do({put, Key, K, V}, File) -> change(File, Key, fun(D) -> lists:keystore(K, 1, D, {K, V}) end);
do({forget, Key, K}, File) -> change(File, Key, fun(D) -> lists:keydelete(K, 1, D) end);
do({drop, Key}, File) -> drop(File, Key), nil;
do({rotate, Key, Fresh}, File) ->
    Data = case ets:lookup(?TAB, Key) of [{_, D, _}] -> D; [] -> [] end,
    drop(File, Key),
    Id = new_id(),
    Merged = lists:foldl(fun({K, V}, D) -> lists:keystore(K, 1, D, {K, V}) end, Data, Fresh),
    store(File, {key(Id), Merged, now_s() + life()}),
    Id;
do({remember, Key, Seconds}, File) -> store(File, {Key, [], now_s() + Seconds}), nil;
do(reset, File) ->
    ets:delete_all_objects(?TAB),
    case File of none -> ok; _ -> dets:delete_all_objects(File) end,
    nil.

%% A session that ended in the meantime stays ended.
change(File, Key, Fun) ->
    case ets:lookup(?TAB, Key) of
        [{_, Data, Until}] -> store(File, {Key, Fun(Data), Until}), true;
        [] -> false
    end.

store(File, Row) ->
    ets:insert(?TAB, Row),
    case File of none -> ok; _ -> _ = dets:insert(File, Row), ok end.
drop(File, Key) ->
    ets:delete(?TAB, Key),
    case {File, Key} of {none, _} -> ok; {_, {h, _, _}} -> ok; _ -> _ = dets:delete(File, Key), ok end.

new_id() -> binary:encode_hex(crypto:strong_rand_bytes(24), lowercase).

close(none) -> ok;
close(File) -> _ = dets:close(File), ok.

open_file(Path) ->
    _ = filelib:ensure_dir(Path),
    %% Private from the first byte on
    case filelib:is_regular(Path) of
        true -> ok;
        false -> _ = file:write_file(Path, <<>>), _ = file:change_mode(Path, 8#600), _ = file:delete(Path)
    end,
    case dets:open_file(lyn_sessions, [{file, Path}, {auto_save, 2000}]) of
        {ok, File} ->
            _ = file:change_mode(Path, 8#600),
            Now = now_s(),
            dets:traverse(File, fun({_, _, U} = Row) ->
                if U > Now -> ets:insert(?TAB, Row); true -> dets:delete(File, element(1, Row)) end,
                continue
            end),
            {{ok, nil}, File};
        {error, Why} ->
            {{error, unicode:characters_to_binary(io_lib:format("~p", [Why]))}, none}
    end.
