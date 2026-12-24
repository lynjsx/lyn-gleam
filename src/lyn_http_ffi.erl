%% The HTTP/1.1 server of lyn-gleam: one process per connection, one request per
%% connection, and a limit on everything a client can make it hold.
%%
%%   LYN_MAX_BODY         bytes of one request body        (12 MB)
%%   LYN_MAX_CONNECTIONS  connections at the same time     (1000)
%%   LYN_HEAD_TIMEOUT_MS  time for the whole request head  (10000)
-module(lyn_http_ffi).
-export([listen/3, stop/1, network/1]).

-define(MAX_HEAD, 65536).
-define(BODY_MS, 120000).    %% for the whole body
-define(STALL_MS, 10000).    %% without a single byte
-define(SEND_MS, 30000).

listen(HostBin, Port, Handler) ->
    Ip = case inet:parse_address(unicode:characters_to_list(HostBin)) of
        {ok, Addr} -> Addr;
        _ when HostBin =:= <<"localhost">> -> {127, 0, 0, 1};
        _ -> bad
    end,
    Opts = [binary, {active, false}, {reuseaddr, true}, {packet, raw}, {backlog, 1024},
            {nodelay, true}, {send_timeout, ?SEND_MS}, {send_timeout_close, true}],
    case Ip of
        bad -> {error, <<"Not an address to listen on: ", HostBin/binary>>};
        _ ->
            case gen_tcp:listen(Port, [{ip, Ip} | Opts]) of
                {ok, Sock} ->
                    {ok, Bound} = inet:port(Sock),
                    Limits = {number("LYN_MAX_BODY", 12582912), number("LYN_MAX_CONNECTIONS", 1000), number("LYN_HEAD_TIMEOUT_MS", 10000)},
                    Pid = spawn(fun() -> receive go -> accept(Sock, Handler, Limits, 0) end end),
                    ok = gen_tcp:controlling_process(Sock, Pid),
                    Pid ! go,
                    {ok, {Pid, Bound}};
                {error, R} ->
                    {error, unicode:characters_to_binary(io_lib:format("Port ~p: ~s", [Port, inet:format_error(R)]))}
            end
    end.

stop({Pid, _}) when is_pid(Pid) ->
    Mon = erlang:monitor(process, Pid),
    Pid ! stop,
    receive {'DOWN', Mon, process, Pid, _} -> nil after 2000 -> erlang:demonitor(Mon, [flush]), nil end.

%% Whom an address counts as: an IPv6 visitor has a whole /64 of them, and may use another one for each request
network(Text) ->
    case inet:parse_ipv6strict_address(unicode:characters_to_list(Text)) of
        {ok, {0, 0, 0, 0, 0, 16#FFFF, A, B}} -> list_to_binary(inet:ntoa({A bsr 8, A band 255, B bsr 8, B band 255}));
        {ok, {0, 0, 0, 0, _, _, _, _}} -> Text;
        {ok, {A, B, C, D, _, _, _, _}} -> list_to_binary([inet:ntoa({A, B, C, D, 0, 0, 0, 0}), "/64"]);
        _ -> Text
    end.

number(Name, Default) ->
    case os:getenv(Name) of
        false -> Default;
        V -> try list_to_integer(string:trim(V)) of N when N > 0 -> N; _ -> Default catch _:_ -> Default end
    end.

accept(Sock, Handler, Limits = {MaxBody, MaxConn, HeadMs}, Open0) ->
    case ended(Open0) of
        stop -> gen_tcp:close(Sock);
        Open ->
            case gen_tcp:accept(Sock, 200) of
                {ok, Client} when Open >= MaxConn ->
                    _ = gen_tcp:send(Client, plain(503, <<"Service Unavailable">>)),
                    gen_tcp:close(Client),
                    accept(Sock, Handler, Limits, Open);
                {ok, Client} ->
                    {Pid, _} = spawn_monitor(fun() -> receive go -> serve(Client, Handler, MaxBody, HeadMs) after 5000 -> ok end end),
                    case gen_tcp:controlling_process(Client, Pid) of
                        ok -> Pid ! go;
                        _ -> exit(Pid, kill), gen_tcp:close(Client)
                    end,
                    accept(Sock, Handler, Limits, Open + 1);
                {error, closed} -> ok;
                {error, timeout} -> accept(Sock, Handler, Limits, Open);
                {error, _} ->
                    %% Out of file handles, for example: wait a little, go on.
                    timer:sleep(50),
                    accept(Sock, Handler, Limits, Open)
            end
    end.

ended(Open) ->
    receive
        stop -> stop;
        {'DOWN', _, process, _, _} -> ended(Open - 1)
    after 0 -> Open
    end.

serve(Sock, Handler, MaxBody, HeadMs) ->
    case request(Sock, MaxBody, HeadMs) of
        {ok, Raw} ->
            Peer = case inet:peername(Sock) of
                {ok, {A, _}} -> unicode:characters_to_binary(inet:ntoa(A));
                _ -> <<"0.0.0.0">>
            end,
            Answer = try Handler(Raw, Peer)
            catch Class:Reason:Stack ->
                io:format(standard_error, "[lyn] a request failed: ~ts~n~tp~n", [lyn_mask_ffi:message(lyn_mask_ffi:failure(Class, Reason, Stack)), lyn_mask_ffi:stack(Stack)]),
                plain(500, <<"Internal Server Error">>)
            end,
            _ = gen_tcp:send(Sock, Answer),
            gen_tcp:close(Sock);
        {refuse, Status, Text} ->
            _ = gen_tcp:send(Sock, plain(Status, Text)),
            %% Read on for a moment: closing on unread bytes would cut off the answer.
            _ = gen_tcp:shutdown(Sock, write),
            drain(Sock, now_ms() + 1000, 1048576),
            gen_tcp:close(Sock);
        gone -> gen_tcp:close(Sock)
    end.

drain(Sock, Until, Left) when Left > 0 ->
    case gen_tcp:recv(Sock, 0, max(0, Until - now_ms())) of
        {ok, D} -> drain(Sock, Until, Left - byte_size(D));
        _ -> ok
    end;
drain(_, _, _) -> ok.

now_ms() -> erlang:monotonic_time(millisecond).

plain(Status, Text) ->
    Reason = case Status of
        400 -> "Bad Request"; 408 -> "Request Timeout"; 413 -> "Payload Too Large";
        431 -> "Request Header Fields Too Large"; 501 -> "Not Implemented";
        503 -> "Service Unavailable"; _ -> "Internal Server Error"
    end,
    [io_lib:format("HTTP/1.1 ~p ~s\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: ~p\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
        [Status, Reason, byte_size(Text)]), Text].

%% ---------------------------------------------------------------------------
%% Reading one request: {ok, Head + blank line + Body}
%% ---------------------------------------------------------------------------

request(Sock, MaxBody, HeadMs) ->
    case head(Sock, <<>>, now_ms() + HeadMs) of
        {ok, Head, Rest} ->
            case framing(Head) of
                {refuse, _, _} = R -> R;
                {length, N} when N > MaxBody -> {refuse, 413, <<"The request is too large">>};
                Frame ->
                    case Frame =/= {length, 0} andalso expects_continue(Head) of
                        true -> _ = gen_tcp:send(Sock, <<"HTTP/1.1 100 Continue\r\n\r\n">>);
                        false -> ok
                    end,
                    Until = now_ms() + ?BODY_MS,
                    Body = case Frame of
                        {length, N} -> fixed(Sock, N - byte_size(Rest), [Rest], Until);
                        chunked -> chunked(Sock, Rest, [], 0, MaxBody, Until)
                    end,
                    case Body of
                        {ok, B} -> {ok, <<Head/binary, "\r\n\r\n", B/binary>>};
                        Other -> Other
                    end
            end;
        Other -> Other
    end.

head(Sock, Acc, Until) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [Head, _] when byte_size(Head) > ?MAX_HEAD -> {refuse, 431, <<"The request head is too large">>};
        [Head, Rest] -> {ok, Head, Rest};
        _ when byte_size(Acc) > ?MAX_HEAD -> {refuse, 431, <<"The request head is too large">>};
        _ ->
            case more(Sock, Until) of
                {ok, D} -> head(Sock, <<Acc/binary, D/binary>>, Until);
                timeout when Acc =:= <<>> -> gone;
                timeout -> {refuse, 408, <<"The request took too long">>};
                gone -> gone
            end
    end.

more(Sock, Until) ->
    case min(?STALL_MS, Until - now_ms()) of
        Left when Left =< 0 -> timeout;
        Left ->
            case gen_tcp:recv(Sock, 0, Left) of
                {ok, D} -> {ok, D};
                {error, timeout} -> timeout;
                {error, _} -> gone
            end
    end.

%% Two ways to read one request are how requests get smuggled past a proxy: refuse
%% everything that isn't plain.
framing(Head) ->
    [_ | Lines] = binary:split(Head, <<"\r\n">>, [global]),
    Bad = {refuse, 400, <<"Malformed request">>},
    case is_binary(unicode:characters_to_binary(Head)) andalso fields(Lines, [], []) of
        false -> Bad; %% (not UTF-8)
        bad -> Bad;
        {[], []} -> {length, 0};
        {[L | Same], []} ->
            case lists:all(fun(X) -> X =:= L end, Same)
                andalso re:run(L, "\\A[0-9]{1,18}\\z") =/= nomatch of
                true -> {length, binary_to_integer(L)};
                false -> Bad
            end;
        {[], [E]} ->
            case string:lowercase(E) of
                <<"chunked">> -> chunked;
                _ -> {refuse, 501, <<"This transfer encoding isn't supported">>}
            end;
        _ -> Bad
    end.

fields([], Len, Enc) -> {Len, Enc};
fields([Line | Rest], Len, Enc) ->
    case binary:match(Line, [<<"\r">>, <<"\n">>, <<0>>]) of
        nomatch ->
            case binary:split(Line, <<":">>) of
                [Name, Value] ->
                    case re:run(Name, "\\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\\z") of
                        nomatch -> bad;
                        _ ->
                            V = string:trim(Value, both, " \t"),
                            case string:lowercase(Name) of
                                <<"content-length">> -> fields(Rest, [V | Len], Enc);
                                <<"transfer-encoding">> -> fields(Rest, Len, [V | Enc]);
                                _ -> fields(Rest, Len, Enc)
                            end
                    end;
                _ -> bad
            end;
        _ -> bad
    end.

expects_continue(Head) ->
    re:run(Head, "\r\nexpect:[ \t]*100-continue[ \t]*(\r\n|\\z)", [caseless]) =/= nomatch.

%% Bytes after the body (a second request) are dropped: one request per connection.
fixed(_, Need, Acc, _) when Need =< 0 ->
    All = iolist_to_binary(lists:reverse(Acc)),
    {ok, binary:part(All, 0, byte_size(All) + Need)};
fixed(Sock, Need, Acc, Until) ->
    case more(Sock, Until) of
        {ok, D} -> fixed(Sock, Need - byte_size(D), [D | Acc], Until);
        timeout -> {refuse, 408, <<"The request took too long">>};
        gone -> gone
    end.

chunked(Sock, Buf, Acc, Size, Max, Until) ->
    case binary:split(Buf, <<"\r\n">>) of
        [Line, Rest] when byte_size(Line) =< 1024 ->
            [Hex | _] = binary:split(Line, <<";">>),
            case re:run(Hex, "\\A[0-9A-Fa-f]{1,8}[ \t]*\\z") of
                nomatch -> {refuse, 400, <<"Malformed request">>};
                _ ->
                    case binary_to_integer(string:trim(Hex), 16) of
                        0 -> {ok, iolist_to_binary(lists:reverse(Acc))};
                        N when Size + N > Max -> {refuse, 413, <<"The request is too large">>};
                        N ->
                            case exactly(Sock, N + 2, [Rest], byte_size(Rest), Until) of
                                {ok, <<Data:N/binary, "\r\n", Next/binary>>} ->
                                    chunked(Sock, Next, [Data | Acc], Size + N, Max, Until);
                                {ok, _} -> {refuse, 400, <<"Malformed request">>};
                                Other -> Other
                            end
                    end
            end;
        _ when byte_size(Buf) > 1024 -> {refuse, 400, <<"Malformed request">>};
        _ ->
            case more(Sock, Until) of
                {ok, D} -> chunked(Sock, <<Buf/binary, D/binary>>, Acc, Size, Max, Until);
                timeout -> {refuse, 408, <<"The request took too long">>};
                gone -> gone
            end
    end.

exactly(_, N, Acc, Have, _) when Have >= N -> {ok, iolist_to_binary(lists:reverse(Acc))};
exactly(Sock, N, Acc, Have, Until) ->
    case more(Sock, Until) of
        {ok, D} -> exactly(Sock, N, [D | Acc], Have + byte_size(D), Until);
        timeout -> {refuse, 408, <<"The request took too long">>};
        gone -> gone
    end.
