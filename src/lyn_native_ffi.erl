%% The C programs of this package: each is compiled once on the computer it runs on, and again when its source changes.
%% They are looked for in the package only, never in the current folder.
-module(lyn_native_ffi).

-export([built/4, helper/0, lock/2, mark/1, unlock/1, held/1]).

%% The program priv/<Name>, made of priv/<Name>.c
built(Name, Libraries, NoCompiler, Failed) ->
    Exe = filename:join(unicode:characters_to_list(lyn_beam_ffi:priv_dir()), Name),
    Src = Exe ++ ".c",
    case up_to_date(Src, Exe) of
        true -> {ok, Exe};
        false -> compile(Src, Exe, Libraries, NoCompiler, Failed)
    end.

up_to_date(Src, Exe) ->
    filelib:is_regular(Exe) andalso filelib:last_modified(Exe) >= filelib:last_modified(Src).

compile(Src, Exe, Libraries, NoCompiler, Failed) ->
    case lists:search(fun(C) -> C =/= false end, [os:find_executable(N) || N <- ["cc", "gcc", "clang"]]) of
        false -> {error, NoCompiler};
        {value, Cc} ->
            Tmp = Exe ++ "." ++ os:getpid() ++ "." ++ integer_to_list(erlang:unique_integer([positive])),
            Port = open_port({spawn_executable, Cc},
                [{args, ["-O2", "-o", Tmp, Src | Libraries]}, binary, exit_status, stderr_to_stdout, use_stdio]),
            case collect(Port, <<>>) of
                {0, _} ->
                    case file:rename(Tmp, Exe) of
                        ok -> {ok, Exe};
                        {error, R} -> _ = file:delete(Tmp), {error, <<Failed/binary, ": ", (unicode:characters_to_binary(file:format_error(R)))/binary>>}
                    end;
                {_, Out} ->
                    _ = file:delete(Tmp),
                    {error, <<Failed/binary, ":\n", Out/binary>>}
            end
    end.

collect(Port, Acc) ->
    receive
        {Port, {data, D}} -> collect(Port, <<Acc/binary, D/binary>>);
        {Port, {exit_status, C}} -> {C, Acc}
    end.

%% ---------------------------------------------------------------------------------------------
%% priv/native/lyn_helper: locks on files, and Linux's sandbox

%% {ok, Program} or {error, Why}; it is only tried once whether it can be built
helper() ->
    case persistent_term:get({?MODULE, helper}, undefined) of
        undefined ->
            global:trans({{?MODULE, helper}, self()}, fun() ->
                case persistent_term:get({?MODULE, helper}, undefined) of
                    undefined ->
                        Made = built("native/lyn_helper", [], <<"it needs a C compiler once, to build a small program: install cc (Debian: gcc)">>,
                                     <<"its small C program can't be built">>),
                        persistent_term:put({?MODULE, helper}, Made),
                        Made;
                    Made -> Made
                end
            end, [node()]);
        Made -> Made
    end.

%% Locks a file (which is made when it isn't there) and waits at most this long for whoever has it: {ok, Lock}, `busy`, or
%% `none` where there is no program for it. The system takes a lock back when this process is gone.
lock(File, Ms) -> hold(["--lock", File, integer_to_list(Ms)]).

%% Makes a file, which mustn't be there, locked
mark(File) -> hold(["--mark", File]).

hold(Args) ->
    case helper() of
        {error, _} -> none;
        {ok, Program} ->
            Port = open_port({spawn_executable, Program}, [{args, Args}, binary, use_stdio, exit_status, hide]),
            receive
                {Port, {data, <<"1">>}} -> {ok, Port};
                {Port, _} -> close(Port), busy
            after 5000 -> close(Port), busy
            end
    end.

%% (waits until it is free again: the next one may ask right away)
unlock(Port) ->
    %% (a program that is gone already takes nobody with it)
    _ = unlink(Port),
    try port_command(Port, <<"x">>) of
        true -> receive {Port, {data, _}} -> ok; {Port, {exit_status, _}} -> ok after 1000 -> ok end
    catch error:badarg -> ok
    end,
    close(Port).

close(Port) ->
    try port_close(Port) catch error:badarg -> true end,
    forget(Port).

forget(Port) ->
    receive {Port, _} -> forget(Port); {'EXIT', Port, _} -> forget(Port) after 0 -> ok end.

%% A letter for each file: `h` somebody holds it, `d` nobody does any more, `n` not locked yet, `g` gone
held([]) -> [];
held(Files) ->
    case helper() of
        {error, _} -> [];
        {ok, Program} ->
            Port = open_port({spawn_executable, Program}, [{args, ["--held" | Files]}, binary, use_stdio, exit_status, hide]),
            held(Port, [])
    end.

held(Port, Said) ->
    receive
        {Port, {data, Data}} -> held(Port, [Said, Data]);
        {Port, {exit_status, _}} -> close(Port), binary_to_list(iolist_to_binary(Said))
    after 5000 -> close(Port), []
    end.
