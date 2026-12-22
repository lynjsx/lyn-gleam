%% Helpers for tests that need more than one process or a raw socket.
-module(lyn_test_ffi).
-export([after_all/2, run/3, raw/2, raw_parts/3, in_parallel/2, crash_in_process/1, silent_connections/2, close_all/1]).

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

%% Runs Fun, then Cleanup, also when Fun fails.
after_all(Cleanup, Fun) -> try Fun() after Cleanup() end.

%% A program with its arguments: {exit status, what it wrote}. 124 when it takes longer than Ms.
run(Program, Args, Ms) ->
    case os:find_executable(unicode:characters_to_list(Program)) of
        false -> {127, <<Program/binary, " isn't installed">>};
        Path ->
            Port = open_port({spawn_executable, Path}, [{args, Args}, exit_status, stderr_to_stdout, binary]),
            ended(Port, <<>>, erlang:monotonic_time(millisecond) + Ms)
    end.

ended(Port, Out, Until) ->
    receive
        {Port, {data, D}} -> ended(Port, <<Out/binary, D/binary>>, Until);
        {Port, {exit_status, S}} -> {S, Out}
    after max(0, Until - erlang:monotonic_time(millisecond)) ->
        {os_pid, Pid} = erlang:port_info(Port, os_pid),
        port_close(Port),
        os:cmd("kill " ++ integer_to_list(Pid)),
        {124, Out}
    end.
