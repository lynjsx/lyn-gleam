%% Helpers for tests that need more than one process or a raw socket.
-module(lyn_test_ffi).
-export([start_lyngl/2, line_like/2, stop_started/1, free_port/0, raw/2, raw_parts/3, in_parallel/2, crash_in_process/1, silent_connections/2, close_all/1]).

%% Sends bytes, returns everything that comes back until the server closes.
raw(Port, Bytes) -> raw_parts(Port, [Bytes], 0).

raw_parts(Port, Parts, WaitMs) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 2000),
    lists:foreach(fun(P) -> _ = gen_tcp:send(S, P), timer:sleep(WaitMs) end, Parts),
    Out = all(S, <<>>),
    gen_tcp:close(S),
    Out.

all(S, Acc) ->
    case gen_tcp:recv(S, 0, 15000) of
        {ok, D} -> all(S, <<Acc/binary, D/binary>>);
        _ -> Acc
    end.

in_parallel(N, Fun) ->
    Me = self(),
    Refs = [begin
        R = make_ref(),
        spawn(fun() -> Me ! {R, Fun(I)} end),
        R
    end || I <- lists:seq(1, N)],
    [receive {R, V} -> V after 20000 -> error(timeout) end || R <- Refs].

%% Runs Fun in a process that gets killed as soon as Fun returns from its work.
crash_in_process(Fun) ->
    {Pid, Mon} = spawn_monitor(fun() -> Fun(), receive never -> ok end end),
    timer:sleep(150),
    exit(Pid, kill),
    receive {'DOWN', Mon, process, Pid, _} -> nil end.

silent_connections(Port, N) ->
    [begin {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 2000), S end
     || _ <- lists:seq(1, N)].

close_all(Socks) -> lists:foreach(fun gen_tcp:close/1, Socks), nil.

%% `lyngl` in a process of its own, as `dev` never returns.
start_lyngl(Dir, Args) ->
    {ok, Here} = file:get_cwd(),
    open_port({spawn_executable, filename:join(Here, "bin/lyngl")},
        [binary, exit_status, stderr_to_stdout, {line, 1000}, {cd, Dir}, {args, Args},
         {env, [{"APP_ENV", false}, {"LYN_SESSION_FILE", false}]}]).

%% Its next line that matches, or its exit code with what it wrote until then.
line_like(Port, Pattern) -> line_like(Port, Pattern, []).

line_like(Port, Pattern, Seen) ->
    receive
        {Port, {data, {_, Line}}} ->
            case re:run(Line, Pattern) of nomatch -> line_like(Port, Pattern, [Seen, Line, "\n"]); _ -> {ok, Line} end;
        {Port, {exit_status, Code}} -> {error, {Code, iolist_to_binary(Seen)}}
    after 60000 -> error({nothing_like, Pattern, iolist_to_binary(Seen)})
    end.

stop_started(Port) ->
    {os_pid, Pid} = erlang:port_info(Port, os_pid),
    _ = os:cmd("kill " ++ integer_to_list(Pid)),
    nil.

free_port() ->
    {ok, S} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(S),
    ok = gen_tcp:close(S),
    Port.
