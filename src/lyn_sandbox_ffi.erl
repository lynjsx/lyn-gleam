%% Runs a program for lyn/sandbox: in a folder of its own, with only the environment it is given, and with limits
%% on its time and output. Shared in large part with lyn-erlang (lyn_remote_demo).
-module(lyn_sandbox_ffi).

-export([own_folder/0, run/4, once/2, ebin_dirs/0]).

-include_lib("kernel/include/file.hrl").

-define(ENVIRONMENT, ["LANG", "LC_ALL", "LC_CTYPE", "TZ", "LD_LIBRARY_PATH", "SYSTEMROOT"]).

%% A new folder that only this user can read
own_folder() ->
    Base = case os:getenv("TMPDIR") of T when is_list(T), T =/= "" -> T; _ -> "/tmp" end,
    Dir = filename:join(filename:absname(Base), "lyn-demo-" ++ binary_to_list(string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(12))))),
    ok = file:make_dir(Dir),
    ok = file:change_mode(Dir, 8#700),
    unicode:characters_to_binary(Dir).

%% One run at a time for the same demo; `busy` after some seconds of waiting
once(Name, Fun) ->
    Lock = {{?MODULE, Name}, self()},
    case global:set_lock(Lock, [node()], 5) of
        false -> {error, nil};
        true -> try {ok, Fun()} after global:del_lock(Lock, [node()]) end
    end.

%% The folders with this framework's compiled code and with the libraries it uses
ebin_dirs() ->
    lists:usort([unicode:characters_to_binary(filename:absname(filename:dirname(File)))
                 || M <- [?MODULE, 'gleam@list'], File <- [code:which(M)], is_list(File)]).

%% Runs `Module:Function()` in an Erlang of its own. {ok, ExitCode, Output} or {error, Why}; whatever it left running
%% is stopped as well.
run(Dir0, Function, Time, Max) ->
    Dir = unicode:characters_to_list(Dir0),
    case erl() of
        none -> {error, <<"it needs the erl program, and this Erlang has none">>};
        Erl ->
            %% (the shell sets what Erlang can't: processor time, the size of a file it writes, no core dump)
            Script = "ulimit -t " ++ integer_to_list(Time div 1000 + 5) ++ "; ulimit -f 40000; ulimit -c 0; exec \"$0\" \"$@\"",
            Port = open_port({spawn_executable, "/bin/sh"}, [
                {args, ["-c", Script, Erl | arguments(Function)]}, {cd, Dir}, {env, environment(Dir)},
                binary, exit_status, stderr_to_stdout, in, use_stdio, hide
            ]),
            Pid = case erlang:port_info(Port, os_pid) of {os_pid, P} -> P; undefined -> none end,
            try wait(Port, erlang:monotonic_time(millisecond) + Time, Time, Max, <<>>)
            after
                %% The program is the leader of a process group of its own (Erlang starts it that way)
                Pid =/= none andalso os:cmd("kill -9 -" ++ integer_to_list(Pid) ++ " 2>/dev/null"),
                try port_close(Port) catch error:badarg -> ok end,
                flush(Port)
            end
    end.

wait(Port, Until, Time, Max, Said) ->
    receive
        {Port, {data, Data}} when byte_size(Said) + byte_size(Data) > Max -> {error, printed(Max)};
        {Port, {data, Data}} -> wait(Port, Until, Time, Max, <<Said/binary, Data/binary>>);
        {Port, {exit_status, Status}} -> {ok, {Status, lyn_beam_ffi:bytes_as_text(binary:part(Said, 0, min(4000, byte_size(Said))))}}
    after max(0, Until - erlang:monotonic_time(millisecond)) ->
        {error, unicode:characters_to_binary(io_lib:format("it took longer than ~p seconds", [round(Time / 100) / 10]))}
    end.

printed(Max) -> unicode:characters_to_binary(io_lib:format("it made more than ~p bytes", [Max])).

flush(Port) ->
    receive {Port, _} -> flush(Port) after 0 -> ok end.

erl() ->
    Root = code:root_dir(),
    case [F || F <- [filename:join([Root, "bin", "erl"]), filename:join([Root, "erts-" ++ erlang:system_info(version), "bin", "erl"])],
               filelib:is_regular(F)] of
        [F | _] -> F;
        [] -> case os:find_executable("erl") of false -> none; F -> F end
    end.

%% No .erlang file, no distribution, one scheduler; at most 512 MB for all its memory and 128 MB for one process.
%% (+JMsingle: on Linux, Erlang's compiler to machine code keeps its code in a file in memory, larger than `ulimit -f`
%% allows; not with this)
arguments(Function) ->
    [F || erlang:system_info(emu_flavor) =:= jit, F <- ["+JMsingle", "true"]] ++
    ["+S", "1:1", "+SDio", "1", "+hmax", "16777216", "+MMscs", "512", "-boot", "no_dot_erlang", "-noshell", "-noinput"] ++
    lists:append([["-pa", unicode:characters_to_list(D)] || D <- ebin_dirs()]) ++
    ["-s", "lyn@sandbox", binary_to_list(Function)].

environment(Dir) ->
    Own = #{"HOME" => Dir, "TMPDIR" => Dir, "PATH" => "/usr/bin:/bin", "ERL_CRASH_DUMP_BYTES" => "0"},
    Given = [Name || {Name, _} <- os:env(), not lists:member(string:uppercase(Name), ?ENVIRONMENT), not is_map_key(Name, Own)],
    [{Name, false} || Name <- Given] ++ maps:to_list(Own).
