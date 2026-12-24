%% What Lyn Studio keeps itself so that its Activity tab has something to show: the last mails, and the last run of each
%% scheduled task (see lyn/activity). In files in the cache folder (`.lyn-cache/studio`), because mail is mostly sent by
%% `lyngl queue:work` and tasks run in `lyngl schedule:work`, which are other processes than the dev server. Shared in
%% large part with lyn-erlang.
%%
%% Mails hold sign-in and reset links and people's addresses, so nothing is kept unless all of this is so:
%%
%%   - it isn't production;
%%   - this program was started by one of Lyn's own commands or serves an app (keep_in/2), and it isn't a test run;
%%   - `on.json` says so, for this machine and a time that isn't over. The dev server writes it when it starts, and each
%%     request that Studio answers makes it last 24 hours from then. A process without APP_ENV can't tell where it is,
%%     and a folder copied to a server would go on collecting mail there.
%%
%% Keeping never changes what the app does: every failure here is silent, and no lock is waited for longer than half a second.
%% Who holds a lock is known to the system (priv/native/lyn_helper.c), which takes it back when the process is gone.
-module(lyn_activity_ffi).

-export([keep_in/2, start/2, renew/2, keeping/0]).
-export([add_mail/7, mails/1, mail/2, clear_mails/1]).
-export([task_key/1, once/2, run_started/1, run_ended/5, runs/2, tells_runs/0]).
%% For tests: `for_test(true)` makes a test run keep things like the app does
-export([for_test/1]).

-define(KEEP_SECONDS, 86400).
-define(MAX_MAILS, 50).
-define(MAX_MAIL_BYTES, 8 * 1024 * 1024).
-define(MAX_BODY, 256 * 1024).
-define(MAX_TEXT, 1000).
-define(MAX_ITEMS, 100).
-define(LOCK_MS, 500). % enough on a busy computer; a task isn't held up for longer
-define(DIED, <<"The task's process ended before it finished">>).

%% ---------------------------------------------------------------------------------------------
%% Whether to keep anything

%% This program keeps mails and runs in this folder, as long as keeping/0 finds that it may
keep_in(Dir0, Production) ->
    Dir = case Production of true -> undefined; false -> unicode:characters_to_list(Dir0) end,
    %% (a new value for a persistent_term makes every process look through its memory: not for nothing)
    persistent_term:get({?MODULE, dir}, undefined) =:= Dir orelse persistent_term:put({?MODULE, dir}, Dir),
    nil.

%% The dev server starts with Studio
start(Dir, Production) ->
    keep_in(Dir, Production),
    renew(Dir, Production),
    _ = prune(unicode:characters_to_list(Dir)),
    nil.

%% Studio is in use here, for the next 24 hours. (Not where only a test, or something else than a server, asks it.)
renew(Dir0, Production) ->
    Dir = unicode:characters_to_list(Dir0),
    case persistent_term:get({?MODULE, dir}, undefined) =:= Dir andalso not test_run() andalso not Production of
        false -> nil;
        true ->
            Until = erlang:system_time(second) + ?KEEP_SECONDS,
            Machine = machine(),
            case on(Dir) of
                %% (a page of Studio makes several requests)
                {Machine, Known} when abs(Known - Until) < 60 -> nil;
                _ ->
                    _ = case folder(Dir) of
                        ok -> write(filename:join(Dir, "on.json"), #{<<"machine">> => Machine, <<"until">> => Until});
                        error -> error
                    end,
                    nil
            end
    end.

%% The folder to keep things in, or `undefined` when nothing is kept (which includes: any more)
keeping() ->
    Dir = persistent_term:get({?MODULE, dir}, undefined),
    case Dir =:= undefined orelse test_run() orelse 'lyn@env':is_production() of
        true -> undefined;
        false ->
            Now = erlang:system_time(second),
            Machine = machine(),
            case on(Dir) of
                %% Nobody looks at them any more
                {_, Until} when Until =< Now -> clear_mails(Dir), undefined;
                {Machine, _} -> case folder(Dir) of ok -> Dir; error -> undefined end;
                _ -> undefined
            end
    end.

for_test(Keep) -> persistent_term:put({?MODULE, for_test}, Keep), nil.

test_run() ->
    persistent_term:get({?MODULE, for_test}, false) =/= true
        andalso lists:any(fun(Name) -> whereis(Name) =/= undefined end, [eunit_server, ct_util_server, test_server]).

machine() ->
    {ok, Name} = inet:gethostname(),
    unicode:characters_to_binary(Name).

on(Dir) ->
    case read(filename:join(Dir, "on.json")) of
        #{<<"machine">> := Machine, <<"until">> := Until} when is_binary(Machine), is_integer(Until) -> {Machine, Until};
        _ -> none
    end.

%% ---------------------------------------------------------------------------------------------
%% Mails

%% Keeps a mail that was handed to a transport. It cuts and masks what it is given, and does nothing when this program
%% keeps none. `Message` is the mail as it was sent: its headers are read from there. Error is <<>> for none.
add_mail(From, To, Subject, Text, Transport, Error, Message) ->
    _ = try
        case keeping() of
            undefined -> ok;
            Dir -> add_mail(Dir, From, To, Subject, Text, Transport, Error, Message)
        end
    catch _:_ -> ok
    end,
    nil.

add_mail(Dir, From, To, Subject, Text0, Transport, Error, Message) ->
    Folder = filename:join(Dir, "mail"),
    ok = folder(Folder),
    Now = erlang:system_time(microsecond),
    {Text, Cut} = lyn_mask_ffi:start(Text0, ?MAX_BODY),
    Status = case {Error, Transport} of
        {<<>>, <<"smtp">>} -> <<"sent">>;
        {<<>>, _} -> <<"logged">>;
        _ -> <<"failed">>
    end,
    ok = write(filename:join(Folder, stamp(Now) ++ ".json"), #{
        <<"sentAt">> => Now div 1000000,
        <<"from">> => or_null(short(From)),
        <<"to">> => [short(To)],
        <<"subject">> => short(Subject),
        <<"transport">> => Transport,
        <<"status">> => Status,
        <<"error">> => or_null(lyn_mask_ffi:message(Error)),
        <<"text">> => or_null(Text), <<"cut">> => Cut,
        <<"headers">> => headers(Message)
    }),
    _ = prune(Dir),
    ok.

%% The headers of a message besides those that have a field of their own
headers(Message) ->
    [Head | _] = binary:split(Message, <<"\r\n\r\n">>),
    Lines = binary:split(re:replace(Head, <<"\r\n[ \t]+">>, <<" ">>, [global, {return, binary}]), <<"\r\n">>, [global]),
    [[short(Name), short(string:trim(Value))]
     || Line <- lists:sublist(Lines, ?MAX_ITEMS), [Name, Value] <- [binary:split(Line, <<":">>)],
        not lists:member(string:lowercase(Name), [<<"from">>, <<"to">>, <<"subject">>])].

%% At most 1,000 characters of a text of any size
short(Text) ->
    {Start, _} = lyn_mask_ffi:start(Text, 4 * ?MAX_TEXT),
    lyn_mask_ffi:cut(Start, ?MAX_TEXT).

or_null(<<>>) -> null;
or_null(Text) -> Text.

%% The kept mails, newest first, after those that are too old are gone; as Studio's page asks for them
mails(Dir) -> [in_list(Id, M) || {Id, M} <- kept(unicode:characters_to_list(Dir))].

kept(Dir) -> [{list_to_binary(filename:basename(F, ".json")), M} || F <- prune(Dir), M <- [read(F)], whole(M)].

%% (the id is compared with those there are: it is never a file's name)
mail(Dir, Id) ->
    case lists:keyfind(Id, 1, kept(unicode:characters_to_list(Dir))) of
        {_, #{<<"text">> := Text, <<"from">> := From, <<"headers">> := Headers, <<"cut">> := Cut} = M} ->
            {j_obj, Fields} = in_list(Id, M),
            None = {j_arr, []},
            {ok, {j_obj, Fields ++ [
                {<<"from">>, jval(From)}, {<<"replyTo">>, j_null}, {<<"cc">>, None}, {<<"bcc">>, None},
                {<<"text">>, jval(Text)}, {<<"html">>, j_null}, {<<"cut">>, {j_bool, Cut}},
                {<<"headers">>, {j_arr, [{j_obj, [{<<"name">>, {j_str, N}}, {<<"value">>, {j_str, V}}]} || [N, V] <- Headers, is_binary(N), is_binary(V)]}},
                {<<"attachments">>, None}
            ]}};
        false -> {error, nil}
    end.

in_list(Id, #{<<"sentAt">> := At, <<"to">> := To, <<"subject">> := Subject, <<"transport">> := Transport, <<"status">> := Status, <<"error">> := Error}) ->
    {j_obj, [
        {<<"id">>, {j_str, Id}}, {<<"sentAt">>, {j_int, At}}, {<<"to">>, {j_arr, [{j_str, A} || A <- To]}}, {<<"recipients">>, {j_int, length(To)}},
        {<<"subject">>, {j_str, Subject}}, {<<"transport">>, {j_str, Transport}}, {<<"status">>, {j_str, Status}}, {<<"error">>, jval(Error)}
    ]}.

jval(null) -> j_null;
jval(T) when is_binary(T) -> {j_str, T};
jval(N) when is_integer(N) -> {j_int, N};
jval(F) when is_float(F) -> {j_float, F}.

%% One that this version wrote
whole(#{<<"sentAt">> := At, <<"to">> := To, <<"subject">> := S, <<"transport">> := T, <<"status">> := Status, <<"headers">> := H, <<"cut">> := Cut,
        <<"error">> := E, <<"from">> := From, <<"text">> := Text}) ->
    is_integer(At) andalso is_list(To) andalso lists:all(fun is_binary/1, To) andalso is_binary(S) andalso is_binary(T)
        andalso lists:member(Status, [<<"sent">>, <<"logged">>, <<"failed">>]) andalso is_list(H) andalso is_boolean(Cut)
        andalso lists:all(fun(V) -> is_binary(V) orelse V =:= null end, [E, From, Text]);
whole(_) -> false.

clear_mails(Dir) ->
    Folder = filename:join(unicode:characters_to_list(Dir), "mail"),
    [file:delete(F) || F <- ours(Folder, ".json") ++ ours(Folder, ".tmp")],
    nil.

%% Deletes the mails that are too old or too many; the files that stay, newest first
prune(Dir) ->
    Folder = filename:join(Dir, "mail"),
    Now = erlang:system_time(second),
    %% (of a process that died while it wrote)
    [file:delete(F) || F <- ours(Folder, ".tmp"), filelib:last_modified(F) =/= 0, age(F, Now) > 60],
    Oldest = digits((Now - ?KEEP_SECONDS) * 1000000),
    prune(lists:reverse(ours(Folder, ".json")), Oldest, 0, 0).

%% The files that Lyn itself wrote, by their names: another file in this folder is somebody else's and stays
ours(Folder, Extension) ->
    Name = case Extension of
        ".json" -> <<"^\\d{16}-[0-9a-f]{8}\\.json\\z">>;
        ".tmp" -> <<"^[0-9a-f]{12}\\.tmp\\z">>
    end,
    [F || F <- files(Folder, Extension), re:run(filename:basename(F), Name, [{capture, none}]) =:= match].

prune([], _, _, _) -> [];
prune([F | Rest], Oldest, Count, Bytes0) ->
    Bytes = Bytes0 + filelib:file_size(F),
    case Count < ?MAX_MAILS andalso Bytes =< ?MAX_MAIL_BYTES andalso filename:basename(F) >= Oldest of
        true -> [F | prune(Rest, Oldest, Count + 1, Bytes)];
        false -> _ = file:delete(F), prune(Rest, Oldest, Count, Bytes)
    end.

age(File, Now) ->
    case file:read_file_info(File, [{time, posix}]) of
        {ok, Info} -> Now - element(6, Info);
        _ -> 0
    end.

%% ---------------------------------------------------------------------------------------------
%% Runs of scheduled tasks

%% A task's name as a file's
task_key(Name) -> binary:encode_hex(crypto:hash(sha, Name), lowercase).

%% The lock of Run now for this task, so that a second one of the same task finds it busy (an error). Where there is no
%% folder or no program for locks, there is none to wait for.
once(Dir0, Name) ->
    Dir = unicode:characters_to_list(Dir0),
    Runs = filename:join(Dir, "runs"),
    case folder(Dir) =:= ok andalso folder(Runs) of
        ok ->
            case lyn_native_ffi:lock(filename:join(Runs, binary_to_list(task_key(Name)) ++ ".lock"), 0) of
                {ok, Lock} -> {ok, fun() -> lyn_native_ffi:unlock(Lock), nil end};
                none -> {ok, fun() -> nil end};
                busy -> {error, nil}
            end;
        _ -> {ok, fun() -> nil end}
    end.

%% Notes that a task starts. Its file is locked until run_ended/5, or until this process is gone.
run_started(Name) ->
    try
        case keeping() of
            undefined -> none;
            Dir ->
                Runs = filename:join(Dir, "runs"),
                ok = folder(Runs),
                At = stamp(erlang:system_time(microsecond)),
                Key = task_key(Name),
                File = filename:join(Runs, At ++ "-" ++ binary_to_list(Key) ++ ".run"),
                {ok, Lock} = lyn_native_ffi:mark(File),
                #{dir => Dir, key => Key, at => list_to_binary(At), file => File, lock => Lock}
        end
    catch _:_ -> none
    end.

%% ...and how it ended: Error is <<>> when it ran. `Names` are those of all tasks there are: others are forgotten.
run_ended(none, _, _, _, _) -> nil;
run_ended(#{dir := Dir, key := Key, at := At, file := File, lock := Lock}, Ran, Ms, Error, Names) ->
    try
        {Status, Why} = case Ran of true -> {<<"ran">>, null}; false -> {<<"failed">>, Error} end,
        remember(Dir, #{Key => #{<<"at">> => At, <<"status">> => Status, <<"durationMs">> => case Ms of {some, N} -> N; none -> null end, <<"error">> => Why}}, [task_key(N) || N <- Names])
    catch _:_ -> ok
    end,
    lyn_native_ffi:unlock(Lock),
    _ = file:delete(File),
    nil.

tells_runs() -> element(1, lyn_native_ffi:helper()) =:= ok.

%% What is known of each of these tasks: {Running, LastRun}, as Studio's page asks for them. Running is null where no
%% program can tell.
runs(Dir, Names) ->
    {Going, Dead, _} = marks(unicode:characters_to_list(Dir)),
    Known = newest(last_runs(unicode:characters_to_list(Dir)), Dead),
    Tells = tells_runs(),
    [begin
         Key = task_key(Name),
         {case Tells of true -> {j_bool, lists:member(Key, Going)}; false -> j_null end,
          case Known of
              #{Key := #{<<"at">> := At, <<"status">> := Status, <<"durationMs">> := Ms, <<"error">> := Error}} ->
                  {j_obj, [{<<"startedAt">>, {j_int, binary_to_integer(binary:part(At, 0, 16)) div 1000000}}, {<<"status">>, {j_str, Status}},
                           {<<"durationMs">>, jval(Ms)}, {<<"error">>, jval(Error)}]};
              _ -> j_null
          end}
     end || Name <- Names].

remember(Dir, Runs, Keys) ->
    case lyn_native_ffi:lock(filename:join(Dir, "schedule.lock"), ?LOCK_MS) of
        {ok, Lock} ->
            try
                {_, Dead, Gone} = marks(Dir),
                All = newest(newest(last_runs(Dir), Dead), Runs),
                ok = write(filename:join(Dir, "schedule.json"), maps:with(Keys, All)),
                [file:delete(F) || F <- Gone],
                ok
            after lyn_native_ffi:unlock(Lock)
            end;
        %% The task isn't held up for this
        _ -> ok
    end.

%% schedule.json; what can't be read isn't there
last_runs(Dir) ->
    case read(filename:join(Dir, "schedule.json")) of
        All when is_map(All) ->
            maps:filter(fun(_, #{<<"at">> := At, <<"status">> := Status, <<"durationMs">> := Ms, <<"error">> := Error}) ->
                                is_binary(At) andalso re:run(At, "^\\d{16}-", [{capture, none}]) =:= match
                                    andalso (is_number(Ms) orelse Ms =:= null)
                                    andalso ((Status =:= <<"ran">> andalso Error =:= null) orelse (Status =:= <<"failed">> andalso is_binary(Error)));
                           (_, _) -> false
                        end, All);
        _ -> #{}
    end.

%% The files of runs that have no end yet: the tasks whose process still holds one, the last run of tasks whose process
%% is gone, and the files of those
marks(Dir) ->
    Files = [{F, At, Key} || F <- files(filename:join(Dir, "runs"), ".run"),
                             {match, [At, Key]} <- [re:run(filename:basename(F), "^(\\d{16}-[0-9a-f]{8})-([0-9a-f]{40})\\.run$", [{capture, all_but_first, binary}])]],
    States = lyn_native_ffi:held([F || {F, _, _} <- Files]),
    lists:foldl(fun({{_, _, Key}, $h}, {Going, Dead, Gone}) -> {[Key | Going], Dead, Gone};
                   ({{F, At, Key}, $d}, {Going, Dead, Gone}) ->
                        Run = #{<<"at">> => At, <<"status">> => <<"failed">>, <<"durationMs">> => null, <<"error">> => ?DIED},
                        {Going, newest(Dead, #{Key => Run}), [F | Gone]};
                   (_, Acc) -> Acc
                end, {[], #{}, []}, lists:zip(Files, States, trim)).

%% Of each task the run that started last
newest(Runs, Others) ->
    maps:merge_with(fun(_, #{<<"at">> := A} = R1, #{<<"at">> := B} = R2) -> case A >= B of true -> R1; false -> R2 end end, Runs, Others).

%% ---------------------------------------------------------------------------------------------
%% Files

%% A folder that only this user can open, made when it isn't there. (Setting its mode fails for somebody else's.)
folder(Dir) ->
    _ = filelib:ensure_dir(Dir),
    _ = file:make_dir(Dir),
    case file:read_link_info(Dir) of
        {ok, Info} when element(3, Info) =:= directory -> case file:change_mode(Dir, 8#700) of ok -> ok; _ -> error end;
        _ -> error
    end.

%% A name that sorts by time: 16 digits of microseconds, and something that no other has
stamp(Us) -> digits(Us) ++ "-" ++ random(4).

digits(Us) -> lists:flatten(io_lib:format("~16..0b", [Us])).

random(Bytes) -> binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(Bytes), lowercase)).

%% The files of a folder with this ending, oldest first
files(Dir, End) ->
    case file:list_dir(Dir) of
        {ok, Names} -> [filename:join(Dir, N) || N <- lists:sort(Names), lists:suffix(End, N)];
        _ -> []
    end.

%% (a pipe or a link that somebody put there isn't read)
read(File) ->
    case file:read_link_info(File) of
        {ok, Info} when element(3, Info) =:= regular ->
            case file:read_file(File) of
                {ok, Bin} -> try json:decode(Bin) catch _:_ -> none end;
                _ -> none
            end;
        _ -> none
    end.

%% Written under another name first, so that nobody reads half of it. Only this user can read it from its first byte.
write(File, Value) ->
    Next = filename:join(filename:dirname(File), random(6) ++ ".tmp"),
    Written = case file:open(Next, [write, exclusive, raw, binary]) of
        {ok, F} ->
            try
                ok = file:change_mode(Next, 8#600),
                ok = file:write(F, json:encode(Value))
            catch error:_ -> error
            after file:close(F)
            end;
        _ -> error
    end,
    case Written =:= ok andalso file:rename(Next, File) of
        ok -> ok;
        _ -> _ = file:delete(Next), error
    end.
