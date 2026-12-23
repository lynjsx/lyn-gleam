%% Runs the demo of a component from a repository for lyn/sandbox, in an Erlang of its own that the system's sandbox keeps
%% from everything else. Shared in large part with lyn-erlang (lyn_remote_demo).
-module(lyn_sandbox_ffi).

-export([own_folder/0, close_folder/1, remove_folder/1, run/3, once/2, ebin_dirs/0, command/3, profile/3, environment/2]).
%% In the other Erlang
-export([child/0, alone/1]).

-define(ENVIRONMENT, ["LANG", "LC_ALL", "LC_CTYPE", "TZ", "LD_LIBRARY_PATH", "SYSTEMROOT"]).
-define(MARK, "LYN_DEMO_MARK").
-define(SANDBOX, "/usr/bin/sandbox-exec").
%% What Erlang's own programs read on Linux: libraries (also those of Nix and Guix), the time zone, the processors
-define(LINUX_FILES, ["/lib", "/lib64", "/usr/lib", "/usr/lib64", "/usr/local/lib", "/nix/store", "/gnu/store", "/etc/ld.so.cache", "/etc/ssl/openssl.cnf",
                      "/etc/localtime", "/usr/share/zoneinfo", "/dev/urandom", "/dev/random", "/proc/cpuinfo", "/sys/devices/system/cpu"]).
%% The exit code of `lyn_helper --confined` when the system has no sandbox
-define(CANT_CONFINE, 77).

%% A new folder that only this user can read
own_folder() ->
    Base = case os:getenv("TMPDIR") of T when is_list(T), T =/= "" -> T; _ -> "/tmp" end,
    Dir = filename:join(filename:absname(Base), "lyn-demo-" ++ binary_to_list(string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(12))))),
    ok = file:make_dir(Dir),
    ok = file:change_mode(Dir, 8#700),
    unicode:characters_to_binary(Dir).

%% Nothing is made in it from now on
close_folder(Dir) -> _ = file:change_mode(Dir, 8#500), nil.

remove_folder(Dir) ->
    _ = file:change_mode(Dir, 8#700),
    _ = file:del_dir_r(Dir),
    nil.

%% One run at a time for the same demo; {error, nil} after some seconds of waiting
once(Name, Fun) ->
    Lock = {{?MODULE, Name}, self()},
    case global:set_lock(Lock, [node()], 5) of
        false -> {error, nil};
        true -> try {ok, Fun()} after global:del_lock(Lock, [node()]) end
    end.

%% The folders with this framework's compiled code and with the libraries it uses
ebin_dirs() ->
    lists:usort([unicode:characters_to_binary(filename:absname(filename:dirname(File)))
                 || M <- [?MODULE, 'gleam@list'], File <- [code:where_is_file(atom_to_list(M) ++ ".beam")], is_list(File)]).

%% The page of the demo whose files are in this folder: {ok, Html}, or {error, Why}. Whatever it left running is stopped too.
run(Dir0, Time, Max) ->
    Dir = unicode:characters_to_list(Dir0),
    case command(os:type(), Dir, Time) of
        {error, Why} -> {error, Why};
        {ok, Program, Args} ->
            Mark = binary_to_list(string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(16)))),
            Port = open_port({spawn_executable, Program}, [
                {args, Args}, {cd, Dir}, {env, environment(Dir, Mark)},
                binary, exit_status, stderr_to_stdout, in, use_stdio, hide
            ]),
            Pid = case erlang:port_info(Port, os_pid) of {os_pid, P} -> P; undefined -> none end,
            try wait(Port, erlang:monotonic_time(millisecond) + Time, Time, Max, []) of
                {over, What} -> {error, text(["The demo was stopped: it ", What])};
                {Status, Said} -> told(answer(Said, list_to_binary(Mark), Max), Status, Said, Dir, Max)
            after
                %% The program is the leader of a process group of its own (Erlang starts it that way)
                Pid =/= none andalso os:cmd("kill -9 -" ++ integer_to_list(Pid) ++ " 2>/dev/null"),
                try port_close(Port) catch error:badarg -> ok end,
                flush(Port)
            end
    end.

told({page, Html}, _, _, _, _) -> {ok, lyn_beam_ffi:bytes_as_text(Html)};
told({error, Why}, _, _, Dir, _) -> {error, text(["The demo doesn't work: ", tidy(Why, Dir)])};
told(too_long, _, _, _, Max) -> {error, text(["The demo was stopped: it ", printed(Max)])};
told(none, ?CANT_CONFINE, Said, Dir, _) -> {error, tidy(Said, Dir)};
told(none, Status, Said, Dir, _) ->
    %% (Erlang itself ended: out of memory, or over one of the shell's limits)
    Why = case tidy(binary:part(Said, 0, min(4000, byte_size(Said))), Dir) of
        <<>> -> io_lib:format("its program ended with code ~p", [Status]);
        Text -> Text
    end,
    {error, text(["The demo doesn't work: ", Why])}.

%% The program to start and its arguments. (The shell sets what Erlang can't: processor time, no file that has anything
%% in it, no core dump.) Always in a sandbox: there is no way around it for a system without one.
command({unix, System}, Dir, Time) ->
    Script = "ulimit -t " ++ integer_to_list(Time div 1000 + 5) ++ "; ulimit -f 0; ulimit -c 0; exec \"$0\" \"$@\"",
    Erlang = [lyn_erl_ffi:program() | arguments()],
    Folders = [Dir | [unicode:characters_to_list(F) || F <- [lyn_beam_ffi:priv_dir() | ebin_dirs()]]],
    Programs = lyn_erl_ffi:programs(),
    case confinement(System, Programs, Folders) of
        {error, Why} -> {error, <<"Demos run only where the system can keep them from your files and the network: ", Why/binary>>};
        Before -> {ok, "/bin/sh", ["-c", Script | Before ++ Erlang]}
    end;
command(_, _, _) -> {error, <<"Demos run on macOS and Linux only: this system has no sandbox for them">>}.

%% (sandbox-exec is always there on macOS: without it, no demo runs)
confinement(darwin, Programs, Folders) -> [?SANDBOX, "-p", profile(Programs, Folders, lyn_erl_ffi:root())];
confinement(_, Programs, Folders) ->
    case lyn_native_ffi:helper() of
        {error, Why} -> {error, Why};
        {ok, Helper} ->
            Libraries = [F || F <- string:split(os:getenv("LD_LIBRARY_PATH", ""), ":", all), F =/= ""],
            [Helper, "--confined", lyn_erl_ffi:root() | Folders] ++ ?LINUX_FILES ++ Libraries ++ ["-x" | Programs] ++ ["--"]
    end.

%% What macOS lets the other Erlang do: a list, everything else is refused. No network at all, so neither Studio's own
%% API nor another Erlang node; no Mach services; nothing is written.
profile(Programs, Folders0, Root) ->
    %% (Homebrew's, MacPorts' and the system's libraries: the crypto module needs OpenSSL)
    Libraries = ["/opt/homebrew/opt", "/opt/homebrew/lib", "/opt/homebrew/Cellar", "/usr/local/opt", "/usr/local/lib", "/usr/local/Cellar",
                 "/opt/local/lib", "/usr/lib", "/System", "/private/var/db/dyld", "/usr/share/zoneinfo", "/private/var/db/timezone"],
    Folders = lists:usort(lists:append([[F, real(F)] || F <- [Root | Folders0]])),
    Files = ["/", "/dev/null", "/dev/urandom", "/dev/random", "/private/etc/localtime"],
    Above = lists:usort(lists:append([above(F) || F <- Folders ++ Libraries ++ Programs]) ++ ["/etc", "/tmp", "/var"]),
    List = fun(Kind, Paths) -> [[" (", Kind, $\s, quoted(P), $)] || P <- Paths] end,
    unicode:characters_to_list([
        "(version 1)\n(deny default)\n",
        "(allow process-exec*", List("literal", lists:usort(lists:append([[P, real(P)] || P <- Programs]))), ")\n",
        "(allow process-fork)\n(allow signal (target same-sandbox))\n(allow sysctl-read)\n",
        "(allow file-read-metadata", List("literal", Above), ")\n",
        "(allow file-read*", List("literal", Files), List("subpath", Folders ++ Libraries), ")\n",
        "(allow file-write-data (literal \"/dev/null\"))\n"
    ]).

%% The sandbox compares paths without symbolic links
real(Path) -> unicode:characters_to_list(lyn_beam_ffi:realpath(unicode:characters_to_binary(Path))).

above(Path) ->
    case filename:dirname(Path) of
        Path -> [];
        Up -> [Up | above(Up)]
    end.

quoted(Path) -> [$", [case C of $" -> "\\\""; $\\ -> "\\\\"; _ -> C end || C <- Path], $"].

%% What came out of the pipe after the mark, which only this Erlang and the other one's own code know: is it a page or a
%% message, how long, and the text. What was printed before it is left out.
answer(Said, Mark, Max) ->
    case binary:split(Said, Mark) of
        [_, <<Kind, Size:64, _/binary>>] when Size > Max, (Kind =:= $p orelse Kind =:= $e) -> too_long;
        [_, <<$p, Size:64, Html:Size/binary>>] -> {page, Html};
        [_, <<$e, Size:64, Why:Size/binary>>] -> {error, Why};
        _ -> none
    end.

wait(Port, Until, Time, Max, Said) ->
    receive
        {Port, {data, Data}} ->
            All = [Said | Data],
            %% (the mark and what is after it aren't the demo's)
            case iolist_size(All) > Max + 1000 of
                true -> {over, printed(Max)};
                false -> wait(Port, Until, Time, Max, All)
            end;
        {Port, {exit_status, Status}} -> {Status, iolist_to_binary(Said)}
    after max(0, Until - erlang:monotonic_time(millisecond)) ->
        {over, io_lib:format("took longer than ~p seconds", [round(Time / 100) / 10])}
    end.

printed(Max) -> io_lib:format("made more than ~p bytes", [Max]).

flush(Port) ->
    receive {Port, _} -> flush(Port) after 0 -> ok end.

%% A message that names the temporary folder says nothing to who reads it
tidy(Said, Dir) ->
    Text = binary:replace(lyn_beam_ffi:bytes_as_text(Said), [text([Dir, "/"]), <<"/private">>], <<>>, [global]),
    string:trim(Text).

text(Chars) -> unicode:characters_to_binary(Chars).

%% No .erlang file, no distribution, one scheduler; at most 512 MB for all its memory and 128 MB for one process.
%% (+JMsingle: on Linux, Erlang's compiler to machine code keeps its code in a file in memory, larger than `ulimit -f`
%% allows; not with this)
arguments() ->
    [F || erlang:system_info(emu_flavor) =:= jit, F <- ["+JMsingle", "true"]] ++
    ["+S", "1:1", "+SDio", "1", "+hmax", "16777216", "+MMscs", "512", "-boot", "no_dot_erlang", "-noshell", "-noinput"] ++
    lists:append([["-pa", unicode:characters_to_list(D)] || D <- ebin_dirs()]) ++
    ["-s", atom_to_list(?MODULE), "child"].

environment(Dir, Mark) ->
    Own = maps:merge(maps:from_list(lyn_erl_ffi:environment()),
                     #{"HOME" => Dir, "TMPDIR" => Dir, "PATH" => "/usr/bin:/bin", "ERL_CRASH_DUMP_BYTES" => "0", ?MARK => Mark}),
    Given = [Name || {Name, _} <- os:env(), not lists:member(string:uppercase(Name), ?ENVIRONMENT), not is_map_key(Name, Own)],
    [{Name, false} || Name <- Given] ++ maps:to_list(Own).

%% ---------------------------------------------------------------------------------------------
%% In the other Erlang

child() ->
    Mark = os:getenv(?MARK),
    os:unsetenv(?MARK),
    [Component, Demo, Title] = [begin {ok, Text} = file:read_file(F), Text end || F <- ["component.lyngl", "demo.lyngl", "title.txt"]],
    {Kind, Text} = case alone(fun() -> 'lyn@sandbox':document(Component, Demo, Title) end) of
        {ok, Html} -> {$p, Html};
        {error, Why} -> {$e, Why}
    end,
    Out = open_port({fd, 1, 1}, [out, binary]),
    port_command(Out, [Mark, Kind, <<(byte_size(Text)):64>>, Text]),
    %% (waits until all of it is out)
    halt(0, [{flush, true}]).

%% In a process of its own, which may need too much memory; what it prints goes nowhere
alone(Fun) ->
    Nowhere = lyn_erl_ffi:printer(none),
    {_, Ref} = spawn_monitor(fun() ->
        group_leader(Nowhere, self()),
        exit({made, case lyn_beam_ffi:attempt(Fun) of
            {ok, Made} -> Made;
            Failed -> Failed
        end})
    end),
    receive
        {'DOWN', Ref, process, _, {made, Made}} -> Made;
        {'DOWN', Ref, process, _, killed} -> {error, <<"it needs too much memory">>};
        {'DOWN', Ref, process, _, Why} -> {error, text(io_lib:format("~0tP", [Why, 30]))}
    end.
