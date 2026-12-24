%% The parts of `lyngl lsp` that Gleam's standard library has no words for: standard input and output as bytes, and the
%% process that checks open files in the background and writes their diagnostics.
%%
%% The checker gets each new text of a file (`check/3`), waits a little after a change, and runs the check in a process of
%% its own, one at a time, killed when it takes too long. What a check finds for a text that has changed since is dropped:
%% the newer text gets its own check. It is the only writer of diagnostics, so they come in the order of the texts.
-module(lyn_lsp_ffi).

-export([stdio_bytes/0, read/1, write/1, start/3, check/3, close/1, wait_idle/1]).

-define(NAME, lyn_lsp_checker).

%% Messages are counted in bytes: read and write bytes, not characters (with the usual encoding, a text with "é" or "—"
%% in it made the server wait for bytes that never came).
stdio_bytes() ->
    ok = io:setopts(standard_io, [binary, {encoding, latin1}]),
    nil.

%% The next N bytes of a message. (`io:get_chars` asks for characters: each byte became one, so "é" came as "Ã©".)
read(N) ->
    case file:read(standard_io, N) of
        {ok, Bytes} -> {ok, iolist_to_binary(Bytes)};
        _ -> {error, nil}
    end.

%% Check: fun(Uri, Text) -> the framed message that publishes the file's diagnostics. Clear: fun(Uri) -> the one that
%% publishes none. TimeoutMs: how long one check may take.
start(Check, Clear, TimeoutMs) ->
    case whereis(?NAME) of
        undefined -> ok;
        Old ->
            % (its name is free at once: it may not be gone yet)
            try unregister(?NAME) catch error:badarg -> ok end,
            exit(Old, kill)
    end,
    Pid = spawn(fun() ->
        loop(#{check => Check, clear => Clear, timeout => TimeoutMs, docs => #{}, queue => [], running => none})
    end),
    register(?NAME, Pid),
    nil.

%% A new text of Uri, checked DelayMs from now (unless another one comes first).
check(Uri, Text, DelayMs) ->
    send({doc, Uri, Text, DelayMs}).

close(Uri) ->
    send({close, Uri}).

%% Waits until nothing is waiting to be checked or being checked, at most TimeoutMs.
wait_idle(TimeoutMs) ->
    case whereis(?NAME) of
        undefined ->
            nil;
        Pid ->
            Ref = monitor(process, Pid),
            Pid ! {idle, self(), Ref},
            receive
                {idle, Ref} -> demonitor(Ref, [flush]), nil;
                {'DOWN', Ref, process, _, _} -> nil
            after TimeoutMs -> demonitor(Ref, [flush]), nil
            end
    end.

send(Msg) ->
    case whereis(?NAME) of
        undefined -> nil;
        Pid -> Pid ! Msg, nil
    end.

loop(St) ->
    receive
        Msg -> loop(start_next(handle(Msg, St)))
    end.

handle({doc, Uri, Text, Delay}, #{docs := Docs} = St) ->
    {Gen, Timer} = case maps:get(Uri, Docs, none) of
        none -> {0, none};
        {G, _, T} -> {G, T}
    end,
    cancel(Timer),
    Next = Gen + 1,
    Due = erlang:send_after(max(0, Delay), self(), {due, Uri, Next}),
    St#{docs := Docs#{Uri => {Next, Text, Due}}};
handle({due, Uri, Gen}, #{docs := Docs, queue := Queue} = St) ->
    case maps:get(Uri, Docs, none) of
        {Gen, Text, _} -> St#{docs := Docs#{Uri => {Gen, Text, none}}, queue := (Queue -- [Uri]) ++ [Uri]};
        _ -> St
    end;
handle({close, Uri}, #{docs := Docs, queue := Queue, clear := Clear} = St) ->
    case maps:get(Uri, Docs, none) of
        {_, _, Timer} -> cancel(Timer);
        none -> ok
    end,
    write(Clear(Uri)),
    St#{docs := maps:remove(Uri, Docs), queue := Queue -- [Uri]};
handle({idle, From, Ref}, St) ->
    case busy(St) of
        false -> From ! {idle, Ref}, St;
        true -> St#{waiting => [{From, Ref} | maps:get(waiting, St, [])]}
    end;
handle({kill, Ref}, #{running := {Ref, Pid, Uri, _, _}, timeout := Timeout} = St) ->
    exit(Pid, kill),
    io:put_chars(standard_error, io_lib:format("lyngl lsp: checking ~ts took longer than ~pms~n", [Uri, Timeout])),
    St;
handle({'DOWN', Ref, process, _, Reason}, #{running := {Ref, _, Uri, Gen, Killer}, docs := Docs} = St) ->
    cancel(Killer),
    case {Reason, maps:get(Uri, Docs, none)} of
        {{lyn_lsp_result, Frame}, {Gen, _, _}} -> write(Frame);
        {{lyn_lsp_result, _}, _} -> ok;
        {killed, _} -> ok;
        {Other, _} -> io:put_chars(standard_error, io_lib:format("lyngl lsp: checking ~ts failed: ~ts~n", [Uri, lyn_mask_ffi:failure(exit, Other, [])]))
    end,
    St#{running := none};
handle(_, St) ->
    St.

start_next(#{running := none, queue := [Uri | Rest], docs := Docs, check := Check, timeout := Timeout} = St) ->
    case maps:get(Uri, Docs, none) of
        {Gen, Text, _} ->
            {Pid, Ref} = spawn_monitor(fun() -> exit({lyn_lsp_result, Check(Uri, Text)}) end),
            Killer = erlang:send_after(Timeout, self(), {kill, Ref}),
            St#{running := {Ref, Pid, Uri, Gen, Killer}, queue := Rest};
        none ->
            start_next(St#{queue := Rest})
    end;
start_next(St) ->
    case {busy(St), maps:get(waiting, St, [])} of
        {false, [_ | _] = Waiting} ->
            [From ! {idle, Ref} || {From, Ref} <- Waiting],
            St#{waiting => []};
        _ ->
            St
    end.

busy(#{running := Running, queue := Queue, docs := Docs}) ->
    Running =/= none orelse Queue =/= [] orelse lists:any(fun({_, _, T}) -> T =/= none end, maps:values(Docs)).

%% A message as the bytes it is. (`io:put_chars` would take them for characters to write in latin1: "é" became one byte,
%% so the message was shorter than it said, and "—" became the text \x{2014}.)
write(Frame) ->
    _ = file:write(standard_io, Frame),
    nil.

cancel(none) -> ok;
cancel(Timer) -> erlang:cancel_timer(Timer), ok.
