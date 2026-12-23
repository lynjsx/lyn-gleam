%% Runs one scheduled task for Lyn Studio's Run now, in an Erlang of its own that loads the app as `lyngl schedule:run`
%% does. So a task that ends its program (`halt/1`), crashes or takes all memory doesn't take the server along; nobody is
%% signed in there; a transaction it leaves open is rolled back; and it goes on when Studio stops waiting, or the page is
%% closed, or the server is stopped.
%%
%% The process that waits for that program isn't the request's: it lives as long as the task, and gives what the task
%% prints to the server's log.

-module(lyn_run_now_ffi).

-export([run/3]).
%% What the other Erlang does
-export([child/0, outcome/2]).

-define(FILE_VAR, "LYN_RUN_NOW").
-define(RUNNING, <<"Not run: it is still running">>).

%% {Status, Ms, Error}: `ran`, `failed`, `skipped`, or `running` when it isn't over after WaitMs
run(Root, Name, WaitMs) ->
    Me = self(),
    %% (not linked: the visitor may go away)
    {Runner, Ref} = spawn_monitor(fun() -> runner(Root, Name, Me) end),
    receive
        {Runner, Result} -> demonitor(Ref, [flush]), Result;
        {'DOWN', Ref, process, Runner, Why} -> result(failed, null, lyn_mask_ffi:message(lyn_mask_ffi:failure(exit, Why, [])))
    after WaitMs ->
        demonitor(Ref, [flush]),
        %% (it may have answered just now)
        receive {Runner, Result} -> Result after 0 -> result(running, null, null) end
    end.

result(Status, Ms, Error) ->
    {atom_to_binary(Status), case Ms of null -> none; _ -> {some, Ms} end, case Error of null -> <<>>; _ -> Error end}.

runner(Root, Name, Asker) ->
    %% One at a time of each task in this server, without starting a program to find out. (The program takes a lock for
    %% the other servers of this folder.) The name is free again when this process is gone.
    Answer = case global:register_name({?MODULE, Name}, self()) of
        no -> result(skipped, null, ?RUNNING);
        yes ->
            Dir = own_folder(),
            try start(Root, Name, filename:join(Dir, "run.json"))
            after file:del_dir_r(Dir)
            end
    end,
    %% (free before the answer is there: the next one may be asked for right away)
    _ = global:whereis_name({?MODULE, Name}) =:= self() andalso global:unregister_name({?MODULE, Name}),
    Asker ! {self(), Answer}.

%% A new folder that only this user can read
own_folder() ->
    Base = case os:getenv("TMPDIR") of T when is_list(T), T =/= "" -> T; _ -> "/tmp" end,
    Dir = filename:join(filename:absname(Base), "lyn-run-now-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12), lowercase))),
    ok = file:make_dir(Dir),
    ok = file:change_mode(Dir, 8#700),
    Dir.

start(Root, Name, File) ->
    ok = file:write_file(File, json:encode(#{<<"root">> => filename:absname(Root), <<"task">> => Name})),
    Otp = filename:absname(code:lib_dir()),
    Paths = [filename:absname(P) || P <- code:get_path(), P =/= ".", string:prefix(filename:absname(P), Otp) =:= nomatch],
    Port = open_port({spawn_executable, lyn_erl_ffi:program()}, [
        {args, ["-boot", "no_dot_erlang", "-noshell", "-noinput", "-pa"] ++ Paths ++ ["-s", atom_to_list(?MODULE), "child"]},
        {env, [{?FILE_VAR, File}, {"ERL_CRASH_DUMP_BYTES", "0"}, {"APP_ENV", app_env()} | lyn_erl_ffi:environment()]},
        binary, exit_status, stderr_to_stdout, in, use_stdio, hide
    ]),
    Code = follow(Port, <<>>),
    case file:read_file(File) of
        {ok, Json} ->
            case try {ok, json:decode(Json)} catch error:_ -> error end of
                {ok, #{<<"status">> := <<"ran">>, <<"ms">> := Ms}} -> result(ran, Ms, null);
                {ok, #{<<"status">> := <<"failed">>, <<"ms">> := Ms, <<"error">> := Error}} -> result(failed, Ms, Error);
                {ok, #{<<"status">> := <<"skipped">>}} -> result(skipped, null, ?RUNNING);
                {ok, #{<<"task">> := _}} -> ended(Code);
                _ -> ended(Code)
            end;
        %% (a task that cleared the folder for temporary files took the note along)
        _ -> ended(Code)
    end.

ended(Code) -> result(failed, null, iolist_to_binary(["The task ended its process (exit code ", integer_to_binary(Code), ")"])).

%% Where the app runs, as this server found out: `lyngl dev` doesn't write it to .env
app_env() -> case 'lyn@env':get(<<"APP_ENV">>, <<>>) of <<>> -> false; Name -> unicode:characters_to_list(Name) end.

%% What the task prints is for the server's log, in whole lines
follow(Port, Rest) ->
    receive
        {Port, {data, Data}} ->
            Text = <<Rest/binary, Data/binary>>,
            case binary:matches(Text, <<"\n">>) of
                [] when byte_size(Text) < 65536 -> follow(Port, Text);
                [] -> log(Text), follow(Port, <<>>);
                Ends ->
                    {At, 1} = lists:last(Ends),
                    log(binary:part(Text, 0, At)),
                    follow(Port, binary:copy(binary:part(Text, At + 1, byte_size(Text) - At - 1)))
            end;
        {Port, {exit_status, Code}} ->
            Rest =:= <<>> orelse log(Rest),
            Code
    end.

log(Text) ->
    _ = try io:put_chars(user, [lyn_mask_ffi:utf8(Text), $\n]) catch _:_ -> ok end,
    ok.

%% ---------------------------------------------------------------------------------------------
%% In the other Erlang

child() ->
    File = os:getenv(?FILE_VAR),
    os:unsetenv(?FILE_VAR),
    %% What is printed goes to the server, and nowhere once that is gone: the task goes on without it
    [begin
         whereis(Name) =:= undefined orelse unregister(Name),
         register(Name, lyn_erl_ffi:printer({fd, Fd, Fd}))
     end || {Name, Fd} <- [{user, 1}, {standard_error, 2}]],
    group_leader(whereis(user), self()),
    {ok, Json} = file:read_file(File),
    #{<<"root">> := Root, <<"task">> := Task} = json:decode(Json),
    note(File, outcome(Root, Task)),
    halt(0).

%% What becomes of the task in the app that is in this folder
outcome(Root, Task) ->
    try run_there(Root, Task)
    catch Class:Why:Stack -> failed([<<"The app doesn't start: ">>, lyn_mask_ffi:failure(Class, Why, Stack)])
    end.

run_there(Root, Task) ->
    App = 'lyn@app':create(Root),
    case 'lyn@app':boot(App) of
        {error, Why} -> failed([<<"The app doesn't start: ">>, Why]);
        {ok, _} ->
            Cfg = 'lyn@app':config(App),
            'lyn@activity':keep_in(Cfg),
            case lyn_activity_ffi:once('lyn@activity':dir(Cfg), Task) of
                {error, _} -> #{<<"status">> => <<"skipped">>};
                {ok, Release} ->
                    try 'lyn@batteries':schedule_run_one(Task) of
                        {ok, {schedule_run, true, {some, Ms}, _}} -> #{<<"status">> => <<"ran">>, <<"ms">> => Ms};
                        {ok, {schedule_run, false, {some, Ms}, Error}} -> #{<<"status">> => <<"failed">>, <<"ms">> => Ms, <<"error">> => Error};
                        {error, _} -> failed(<<"The task isn't there when the app is started for it: register it in the module that lyn.json names as \"bootstrap\"">>)
                    after Release()
                    end
            end
    end.

%% (written whole before it has its name: a program that is killed leaves the note before it)
note(File, Note) ->
    case file:write_file(File ++ ".new", json:encode(Note)) of
        ok -> _ = file:rename(File ++ ".new", File), ok;
        %% (the server was stopped, and the folder is gone)
        _ -> ok
    end.

failed(Why) -> #{<<"status">> => <<"failed">>, <<"ms">> => null, <<"error">> => lyn_mask_ffi:message(iolist_to_binary(Why))}.
