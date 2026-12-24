%% Helpers for tests that need more than one process or a raw socket.
-module(lyn_test_ffi).
-export([damage_sessions/2, hold_for/2, failing/1, leave_running/2, kill_me/0, clear_run_files/1, own_vm/0, ended_pid/0, helper_pid/0, make_old/1, folders_in_use_every/1, bytes/2, local/1, local_at/1, chmod/2, parse_local/1, outcome/2, command/4, stop_listening/1,
         sandbox_environment/1,
         after_all/2, run/3, raw/2, raw_to/3, own_address/0, raw_parts/3, in_parallel/2, crash_in_process/1, silent_connections/2, close_all/1, lsp_in_vm/1,
         fake_stdio/1, stdio_contents/1, log_of/1, asked_during/1]).

%% Fails in one of these ways, with a secret among the arguments of the call
failing(<<"function_clause">>) -> lists:nth(<<"s3cret-argument">>, [1]);
failing(<<"undef">>) -> erlang:apply(no_such_module, call, [<<"s3cret-argument">>]);
failing(<<"badarg">>) -> binary_to_integer(iolist_to_binary([<<"s3cret">>, <<"-argument">>]));
failing(<<"noproc">>) -> gen_server:call(nobody_has_this_name, {password, <<"s3cret-argument">>});
failing(<<"exit">>) -> exit({{shutdown, 1}, {some, call, [<<"s3cret-argument">>]}});
failing(<<"throw">>) -> throw({failed, [{m, f, [<<"s3cret-argument">>], []}]}).

%% Ends the process that has the sessions' file, so nothing is in memory, and damages the file
damage_sessions(Path, How) ->
    {ok, Open} = file:read_file(Path),
    case whereis(lyn_store) of
        undefined -> ok;
        Pid -> Mon = erlang:monitor(process, Pid), exit(Pid, kill), receive {'DOWN', Mon, _, _, _} -> ok end
    end,
    %% (the table closes itself a moment later)
    closed(100),
    {ok, Bytes} = file:read_file(Path),
    case How of
        <<"none">> -> ok;
        %% as it was when the server was killed
        <<"killed">> -> ok = file:write_file(Path, Open);
        <<"empty">> -> ok = file:write_file(Path, <<>>);
        <<"text">> -> ok = file:write_file(Path, <<"hello">>);
        <<"half">> -> ok = file:write_file(Path, binary:part(Bytes, 0, byte_size(Bytes) div 2));
        <<"missing">> ->
            {ok, T} = dets:open_file(damaged_sessions, [{file, binary_to_list(Path)}]),
            [{Key, _, _} | _] = dets:match_object(T, {{r, '_'}, '_', '_'}),
            ok = dets:delete(T, Key), ok = dets:close(T);
        <<"unreadable">> -> ok = file:change_mode(Path, 0)
    end,
    nil.

closed(0) -> error(still_open);
closed(N) -> case dets:info(lyn_sessions) of undefined -> ok; _ -> timer:sleep(10), closed(N - 1) end.

%% A program that goes on when this one has ended
leave_running(Program, Args) ->
    _ = open_port({spawn_executable, os:find_executable(binary_to_list(Program))}, [{args, Args}]),
    nil.

kill_me() -> exit(self(), kill), receive never -> nil end.

%% As a task that clears the folder for temporary files, but only what is of the app in this folder
clear_run_files(Of) ->
    [file:del_dir_r(filename:dirname(F)) || F <- filelib:wildcard(filename:join(os:getenv("TMPDIR", "/tmp"), "lyn-run-now-*/run.json")),
                                            {ok, Json} <- [file:read_file(F)], binary:match(Json, filename:basename(Of)) =/= nomatch],
    nil.

own_vm() -> list_to_binary(os:getpid()).

%% (each shell says its own number, and its parent's, and ends)
ended_pid() -> string:trim(list_to_binary(os:cmd("echo $$"))).
helper_pid() -> string:trim(list_to_binary(os:cmd("echo $PPID"))).

make_old(Path) ->
    ok = file:change_time(Path, calendar:gregorian_seconds_to_datetime(calendar:datetime_to_gregorian_seconds(calendar:local_time()) - 3600)),
    nil.

folders_in_use_every(Ms) -> persistent_term:put({lyn_temp_ffi, use_ms}, Ms), nil.

%% N bytes that are no text
bytes(Byte, N) -> binary:copy(<<Byte>>, N).

local(Unix) ->
    {{Y, Mo, D}, {H, Mi, _}} = calendar:system_time_to_local_time(Unix, second),
    {Y, Mo, D, H, Mi}.

local_at(Unix) ->
    {{Y, Mo, D}, {H, Mi, _}} = calendar:system_time_to_local_time(Unix, second),
    {Y, Mo, D, H, Mi, calendar:day_of_the_week(Y, Mo, D) rem 7}.

chmod(File, Mode) -> file:change_mode(File, Mode), nil.

parse_local(<<Y:4/binary, "-", Mo:2/binary, "-", D:2/binary, " ", H:2/binary, ":", Mi:2/binary, ":", S:2/binary>>) ->
    [Y1, Mo1, D1, H1, Mi1, S1] = [binary_to_integer(N) || N <- [Y, Mo, D, H, Mi, S]],
    [Utc | _] = calendar:local_time_to_universal_time_dst({{Y1, Mo1, D1}, {H1, Mi1, S1}}),
    {ok, calendar:datetime_to_gregorian_seconds(Utc) - 62167219200}.

%% (in this program: what the Erlang that Run now starts does)
outcome(Root, Task) ->
    #{<<"status">> := Status} = lyn_run_now_ffi:outcome(Root, Task),
    Status.

%% A lock that is given back after so many milliseconds
hold_for(File, Ms) ->
    Me = self(),
    Other = spawn_link(fun() ->
        {ok, Lock} = lyn_native_ffi:lock(File, 2000),
        Me ! {self(), held},
        timer:sleep(Ms),
        lyn_native_ffi:unlock(Lock)
    end),
    receive {Other, held} -> nil end.

%% The environment that lyn_sandbox_ffi gives
sandbox_environment(Dir) ->
    Given = maps:from_list([{N, V} || {N, V} <- lyn_sandbox_ffi:environment(unicode:characters_to_list(Dir), "a mark")]),
    [{unicode:characters_to_binary(N), unicode:characters_to_binary(V)}
     || {N, V} <- maps:to_list(maps:merge(maps:from_list(os:env()), Given)), V =/= false].

%% Sends bytes, returns everything that comes back until the server closes.
raw(Port, Bytes) -> raw_parts(Port, [Bytes], 0).

raw_parts(Port, Parts, WaitMs) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 2000),
    lists:foreach(fun(P) -> _ = gen_tcp:send(S, P), timer:sleep(WaitMs) end, Parts),
    Out = all(S, <<>>),
    gen_tcp:close(S),
    Out.

%% The same to another address of this computer: the server then sees that address connect, as from the network.
raw_to(Address, Port, Bytes) ->
    {ok, Ip} = inet:parse_address(binary_to_list(Address)),
    {ok, S} = gen_tcp:connect(Ip, Port, [binary, {active, false}], 2000),
    _ = gen_tcp:send(S, Bytes),
    Out = all(S, <<>>),
    gen_tcp:close(S),
    Out.

%% This computer's address in its network.
own_address() ->
    {ok, Interfaces} = inet:getifaddrs(),
    Up = [list_to_binary(inet:ntoa(A)) || {_, Opts} <- Interfaces, lists:member(up, proplists:get_value(flags, Opts, [])),
                                          {addr, {N, _, _, _} = A} <- Opts, N =/= 127, N =/= 169],
    case Up of [A | _] -> {ok, A}; [] -> {error, nil} end.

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

%% Runs `lyngl lsp` in this VM (so that the tests' coverage counts it), with Input as its standard input. Returns its exit
%% code and the bytes it wrote.
lsp_in_vm(Input) ->
    Io = fake_stdio(Input),
    Me = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() ->
        group_leader(Io, self()),
        Me ! {Ref, 'lyn@cli':run([<<"lsp">>])}
    end),
    Code = receive {Ref, C} -> C after 60000 -> exit(Pid, kill), -1 end,
    receive {'DOWN', Mon, process, Pid, _} -> ok end,
    case whereis(lyn_lsp_checker) of
        undefined -> ok;
        Checker -> exit(Checker, kill)
    end,
    {Code, stdio_contents(Io)}.

%% A standard input and output as `bin/lyngl lsp` has them (bytes, latin1): it reads Input and keeps what is written.
fake_stdio(Input) ->
    spawn(fun() -> io_server(Input, []) end).

%% What this writes to standard error meanwhile (as other processes do)
log_of(Run) ->
    Usual = whereis(standard_error),
    Io = fake_stdio(<<>>),
    unregister(standard_error),
    register(standard_error, Io),
    try Run() after
        unregister(standard_error),
        register(standard_error, Usual)
    end,
    unicode:characters_to_binary(stdio_contents(Io)).

%% What was written to a fake_stdio (and stops it).
stdio_contents(Io) ->
    Ref = monitor(process, Io),
    Io ! {contents, self()},
    receive
        {contents, Out} -> demonitor(Ref, [flush]), Out;
        {'DOWN', Ref, process, _, _} -> <<>>
    end.

io_server(In, Out) ->
    receive
        {io_request, From, ReplyAs, Req} ->
            {Reply, In2, Out2} = io_req(Req, In, Out),
            From ! {io_reply, ReplyAs, Reply},
            io_server(In2, Out2);
        {contents, From} ->
            From ! {contents, iolist_to_binary(lists:reverse(Out))}
    end.

io_req({setopts, _}, In, Out) -> {ok, In, Out};
io_req(getopts, In, Out) -> {[binary, {encoding, latin1}], In, Out};
io_req({get_line, _, _}, <<>>, Out) -> {eof, <<>>, Out};
io_req({get_line, _, _}, In, Out) ->
    case binary:match(In, <<"\n">>) of
        {P, 1} -> <<Line:(P + 1)/binary, Rest/binary>> = In, {Line, Rest, Out};
        nomatch -> {In, <<>>, Out}
    end;
io_req({get_chars, _, _, _}, <<>>, Out) -> {eof, <<>>, Out};
io_req({get_chars, Enc, _, N}, In, Out) ->
    {Bytes, Rest} = case In of
        <<B:N/binary, R/binary>> -> {B, R};
        _ -> {In, <<>>}
    end,
    %% (as a latin1 device does: asked for characters, it gives one for each byte)
    case Enc of
        latin1 -> {Bytes, Rest, Out};
        unicode -> {unicode:characters_to_binary(Bytes, latin1, unicode), Rest, Out}
    end;
io_req({put_chars, latin1, Chars}, In, Out) -> {ok, In, [iolist_to_binary(Chars) | Out]};
io_req({put_chars, unicode, Chars}, In, Out) ->
    %% (as a latin1 device does: one byte for a character under 256, and \x{...} for the others)
    Bytes = << <<(if C < 256 -> <<C>>; true -> iolist_to_binary(io_lib:format("\\x{~.16B}", [C])) end)/binary>>
               || C <- unicode:characters_to_list(Chars) >>,
    {ok, In, [Bytes | Out]};
io_req({put_chars, Enc, M, F, A}, In, Out) -> io_req({put_chars, Enc, apply(M, F, A)}, In, Out);
io_req({requests, Reqs}, In, Out) ->
    lists:foldl(fun(R, {_, I, O}) -> io_req(R, I, O) end, {ok, In, Out}, Reqs);
io_req(_, In, Out) -> {{error, enotsup}, In, Out}.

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

%% `lyngl` with these arguments, in this program: {exit code, what it printed, errors too}. One that goes on (a server, a
%% worker): when it has printed Until, During gets what it printed; then it is stopped, and the code is -1. -2: it took
%% longer than Ms.
command(Args, Until, During, Ms) ->
    Io = spawn(fun() -> text_io([]) end),
    Real = whereis(standard_error),
    true = unregister(standard_error),
    true = register(standard_error, Io),
    {Pid, Mon} = spawn_monitor(fun() ->
        group_leader(Io, self()),
        exit({code, 'lyn@cli':run(Args)})
    end),
    try
        Code = command_ends(Pid, Mon, Io, Until, During, erlang:monotonic_time(millisecond) + Ms),
        {Code, printed(Io)}
    after
        exit(Pid, kill),
        unregister(standard_error),
        register(standard_error, Real),
        exit(Io, kill)
    end.

command_ends(Pid, Mon, Io, Until, During, End) ->
    receive
        {'DOWN', Mon, process, Pid, {code, Code}} -> Code;
        {'DOWN', Mon, process, Pid, Why} -> error({the_command_stopped, Why})
    after 30 ->
        Text = printed(Io),
        case Until =/= <<>> andalso binary:match(Text, Until) =/= nomatch of
            true -> During(Text), -1;
            false ->
                case erlang:monotonic_time(millisecond) > End of
                    true -> -2;
                    false -> command_ends(Pid, Mon, Io, Until, During, End)
                end
        end
    end.

printed(Io) ->
    Io ! {contents, self()},
    receive {contents, Out} -> Out end.

%% As a terminal: text in UTF-8, nothing to read
text_io(Out) ->
    receive
        {contents, From} -> From ! {contents, iolist_to_binary(lists:reverse(Out))}, text_io(Out);
        {io_request, From, ReplyAs, Req} ->
            {Reply, Out2} = case Req of
                {put_chars, unicode, M, F, A} -> {ok, [unicode:characters_to_binary(apply(M, F, A)) | Out]};
                {put_chars, latin1, M, F, A} -> {ok, [unicode:characters_to_binary(apply(M, F, A), latin1) | Out]};
                {put_chars, unicode, Chars} -> {ok, [unicode:characters_to_binary(Chars) | Out]};
                {put_chars, latin1, Chars} -> {ok, [unicode:characters_to_binary(Chars, latin1) | Out]};
                {setopts, _} -> {ok, Out};
                getopts -> {[binary, {encoding, unicode}], Out};
                _ -> {eof, Out}
            end,
            From ! {io_reply, ReplyAs, Reply},
            text_io(Out2)
    end.

%% Ends the server of this program that listens at Port.
stop_listening(Port) ->
    [begin
        {connected, Owner} = erlang:port_info(P, connected),
        exit(Owner, kill)
     end || P <- erlang:ports(), erlang:port_info(P, name) =:= {name, "tcp_inet"},
            {ok, Port} =:= inet:port(P), {error, enotconn} =:= inet:peername(P)],
    nil.

%% What this process asks of the disk, the database and the framework's store as a whole while it does something:
%% <<"file:read_file_info">>, <<"lyn_sqlite_ffi:run">>. (Each whole walk through the store copies all that is in it.)
asked_during(Work) ->
    Watched = [{file, '_', '_'}, {prim_file, '_', '_'}, {filelib, '_', '_'}, {lyn_sqlite_ffi, '_', '_'},
               {ets, foldl, 3}, {ets, tab2list, 1}, {ets, match, '_'}, {ets, match_object, '_'}, {ets, select, '_'}],
    [{module, _} = code:ensure_loaded(M) || M <- [file, prim_file, filelib, lyn_sqlite_ffi, ets]],
    [erlang:trace_pattern(P, true, [global]) || P <- Watched],
    Notes = spawn_link(fun() -> notes([]) end),
    erlang:trace(self(), true, [call, {tracer, Notes}]),
    Result = try Work() after
        erlang:trace(self(), false, [call]),
        [erlang:trace_pattern(P, false, [global]) || P <- Watched]
    end,
    Delivered = erlang:trace_delivered(self()),
    receive {trace_delivered, _, Delivered} -> ok end,
    Notes ! {told, self()},
    receive {notes, Asked} -> {Result, Asked} end.

notes(Asked) ->
    receive
        {trace, _, call, {_, native_name_encoding, _}} -> notes(Asked);
        {trace, _, call, {M, F, _}} -> notes([iolist_to_binary(io_lib:format("~s:~s", [M, F])) | Asked]);
        {told, Who} -> Who ! {notes, lists:reverse(Asked)}
    end.
