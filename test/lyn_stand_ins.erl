%% Servers for tests, on this computer only: SMTP (with TLS), S3, Redis.
-module(lyn_stand_ins).
-export([with_mail/1, smtp/1, mails/0, s3/0, redis/0, redis_that_goes/0]).

listen(Opts) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}, {ip, {127, 0, 0, 1}} | Opts]),
    {ok, Port} = inet:port(L),
    {L, Port}.

%% The listening socket belongs to a process of its own, which outlives the test's
serve(Opts, Handle) ->
    Me = self(),
    spawn(fun() ->
        {L, Port} = listen(Opts),
        Me ! {port, self(), Port},
        accept(L, Handle)
    end),
    receive {port, _, Port} -> Port after 5000 -> error(no_server) end.

accept(L, Handle) ->
    {ok, S} = gen_tcp:accept(L),
    Pid = spawn(fun() -> receive go -> Handle(S) end end),
    ok = gen_tcp:controlling_process(S, Pid),
    Pid ! go,
    accept(L, Handle).

%% --- SMTP: 250 for everything, and keeps what was said ---------------------

smtp(Mode) ->
    {ok, _} = application:ensure_all_started(ssl),
    San = {'Extension', {2, 5, 29, 17}, false, [{dNSName, "localhost"}]},
    Key = [{key, {namedCurve, secp256r1}}, {digest, sha256}],
    #{server_config := Server, client_config := Client} = public_key:pkix_test_data(#{
        server_chain => #{root => Key, intermediates => [], peer => [{extensions, [San]} | Key]},
        client_chain => #{root => Key, intermediates => [], peer => Key}}),
    Pem = public_key:pem_encode([{'Certificate', C, not_encrypted} || C <- proplists:get_value(cacerts, Client)]),
    Ca = os:getenv("TMPDIR", "/tmp") ++ "/lyn-gleam-ca-" ++ os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".pem",
    ok = file:write_file(Ca, Pem),
    put(certificates, [Ca | certificates()]),
    Tls = [{K, V} || {K, V} <- Server, K =/= cacerts] ++ [{cacerts, proplists:get_value(cacerts, Server)}, {verify, verify_none}],
    Port = serve([{packet, line}], fun(S) ->
        case Mode of
            <<"implicit">> ->
                case ssl:handshake(S, Tls, 5000) of
                    {ok, T} -> ssl:send(T, <<"220 hi\r\n">>), talk(ssl, T, Mode, Tls, true, []);
                    _ -> ok
                end;
            _ -> gen_tcp:send(S, <<"220 hi\r\n">>), talk(gen_tcp, S, Mode, Tls, false, [])
        end
    end),
    {Port, list_to_binary(Ca)}.

certificates() -> case get(certificates) of undefined -> []; Files -> Files end.

%% Runs a test and removes the certificates that it asked for
with_mail(Test) ->
    try Test() after [file:delete(F) || F <- certificates()], erase(certificates) end.

talk(Mod, S, Mode, Tls, Safe, Said) ->
    case Mod:recv(S, 0, 5000) of
        {ok, <<"STARTTLS", _/binary>>} when Mode =:= <<"starttls">> ->
            Mod:send(S, <<"220 go\r\n">>),
            case ssl:handshake(S, Tls, 5000) of
                {ok, T} -> talk(ssl, T, Mode, Tls, true, Said);
                _ -> keep(Safe, Said)
            end;
        {ok, <<"STARTTLS", _/binary>>} ->
            Mod:send(S, <<"502 no\r\n">>), talk(Mod, S, Mode, Tls, Safe, Said);
        {ok, <<"EHLO", _/binary>>} ->
            Mod:send(S, <<"250-me\r\n250 AUTH PLAIN\r\n">>), talk(Mod, S, Mode, Tls, Safe, Said);
        {ok, <<"AUTH PLAIN ", B64/binary>>} ->
            Mod:send(S, <<"235 ok\r\n">>),
            talk(Mod, S, Mode, Tls, Safe, [[<<"AUTH ">>, base64:decode(string:trim(B64)), $\n] | Said]);
        {ok, <<"DATA", _/binary>>} ->
            Mod:send(S, <<"354 go\r\n">>),
            Mail = iolist_to_binary(data(Mod, S)),
            [_, Body] = binary:split(Mail, <<"\r\n\r\n">>),
            Mod:send(S, <<"250 ok\r\n">>),
            talk(Mod, S, Mode, Tls, Safe, [[<<"BODY ">>, base64:decode(Body), $\n] | Said]);
        {ok, <<"QUIT", _/binary>>} -> Mod:send(S, <<"221 bye\r\n">>), keep(Safe, Said);
        {ok, Line} ->
            Mod:send(S, <<"250 ok\r\n">>), talk(Mod, S, Mode, Tls, Safe, [[string:trim(Line), $\n] | Said]);
        _ -> keep(Safe, Said)
    end.

data(Mod, S) ->
    case Mod:recv(S, 0, 5000) of
        {ok, <<".\r\n">>} -> [];
        {ok, <<"..", R/binary>>} -> [<<".">>, R | data(Mod, S)];
        {ok, L} -> [L | data(Mod, S)]
    end.

keep(Safe, Said) ->
    Talk = iolist_to_binary([[<<"tls=">>, atom_to_binary(Safe), $\n] | lists:reverse(Said)]),
    lyn_beam_ffi:kv_put(<<"test:mails">>, [Talk | mails()]).

%% The newest first
mails() ->
    case lyn_beam_ffi:kv_get(<<"test:mails">>) of {ok, L} -> L; _ -> [] end.

%% --- S3: checks the signature as the service does ---------------------------

s3() ->
    serve([{packet, http_bin}], fun(S) ->
        {ok, {http_request, Method, {abs_path, Path}, _}} = gen_tcp:recv(S, 0, 5000),
        Hs = headers(S),
        ok = inet:setopts(S, [{packet, raw}]),
        Body = case binary_to_integer(maps:get(<<"content-length">>, Hs, <<"0">>)) of
            0 -> <<>>;
            N -> {ok, B} = gen_tcp:recv(S, N, 5000), B
        end,
        Key = <<"test:s3:", Path/binary>>,
        {Status, Out} = case signed(atom_to_binary(Method), Path, Hs, Body) of
            false -> {403, <<"SignatureDoesNotMatch">>};
            true when Method =:= 'PUT' -> lyn_beam_ffi:kv_put(Key, Body), {200, <<>>};
            true when Method =:= 'DELETE' -> lyn_beam_ffi:kv_del(Key), {204, <<>>};
            true ->
                case lyn_beam_ffi:kv_get(Key) of {ok, V} -> {200, V}; _ -> {404, <<"NoSuchKey">>} end
        end,
        gen_tcp:send(S, [<<"HTTP/1.1 ">>, integer_to_binary(Status), <<" x\r\nConnection: close\r\nContent-Length: ">>,
            integer_to_binary(byte_size(Out)), <<"\r\n\r\n">>, Out]),
        gen_tcp:close(S)
    end).

headers(S) ->
    case gen_tcp:recv(S, 0, 5000) of
        {ok, {http_header, _, K, _, V}} -> (headers(S))#{string:lowercase(text(K)) => V};
        {ok, http_eoh} -> #{}
    end.

text(A) when is_atom(A) -> atom_to_binary(A);
text(B) -> B.

signed(Method, Path, Hs, Body) ->
    #{<<"host">> := Host, <<"x-amz-date">> := Date, <<"x-amz-content-sha256">> := Sum, <<"authorization">> := Auth} = Hs,
    Hex = fun(B) -> string:lowercase(binary:encode_hex(B)) end,
    Day = binary:part(Date, 0, 8),
    Scope = <<Day/binary, "/eu-1/s3/aws4_request">>,
    Names = <<"host;x-amz-content-sha256;x-amz-date">>,
    Canon = iolist_to_binary([Method, $\n, Path, "\n\nhost:", Host, "\nx-amz-content-sha256:", Sum, "\nx-amz-date:", Date, "\n\n", Names, $\n, Sum]),
    ToSign = iolist_to_binary(["AWS4-HMAC-SHA256\n", Date, $\n, Scope, $\n, Hex(crypto:hash(sha256, Canon))]),
    Key = lists:foldl(fun(X, K) -> crypto:mac(hmac, sha256, K, X) end, <<"AWS4SK">>, [Day, <<"eu-1">>, <<"s3">>, <<"aws4_request">>]),
    Sig = Hex(crypto:mac(hmac, sha256, Key, ToSign)),
    Sum =:= Hex(crypto:hash(sha256, Body)) andalso
        Auth =:= <<"AWS4-HMAC-SHA256 Credential=AK/", Scope/binary, ", SignedHeaders=", Names/binary, ", Signature=", Sig/binary>>.

%% --- Redis: GET SET DEL SADD SMEMBERS SCAN STRLEN TTL, after AUTH pw ------------------------

redis() ->
    T = ets:new(redis, [public, set]),
    Port = serve([{packet, line}], fun(S) -> redis_talk(S, T, false) end),
    ets:give_away(T, whereis(init), nil),
    Port.

%% Answers the first connection, and is gone
redis_that_goes() ->
    Me = self(),
    spawn(fun() ->
        {L, Port} = listen([{packet, line}]),
        Me ! {port, self(), Port},
        {ok, S} = gen_tcp:accept(L),
        gen_tcp:close(L),
        redis_talk(S, none, false)
    end),
    receive {port, _, Port} -> Port after 5000 -> error(no_server) end.

redis_talk(S, T, In) ->
    case gen_tcp:recv(S, 0, 5000) of
        {ok, <<"*", N/binary>>} ->
            Args = [begin
                {ok, <<"$", L/binary>>} = gen_tcp:recv(S, 0, 5000),
                Size = binary_to_integer(string:trim(L)),
                ok = inet:setopts(S, [{packet, raw}]),
                {ok, <<A:Size/binary, "\r\n">>} = gen_tcp:recv(S, Size + 2, 5000),
                ok = inet:setopts(S, [{packet, line}]),
                A
            end || _ <- lists:seq(1, binary_to_integer(string:trim(N)))],
            {Out, Now} = case Args of
                [<<"AUTH">>, <<"pw">>] -> {<<"+OK\r\n">>, true};
                _ when not In -> {<<"-NOAUTH\r\n">>, false};
                _ -> {redis_do(T, Args), true}
            end,
            gen_tcp:send(S, Out),
            redis_talk(S, T, Now);
        _ -> ok
    end.

redis_do(_, [<<"PING">>]) -> <<"+PONG\r\n">>;
redis_do(_, [<<"SELECT">>, _]) -> <<"+OK\r\n">>;
redis_do(T, [<<"SET">>, K, V, <<"EX">>, Seconds]) -> ets:insert(T, [{K, V}, {{ttl, K}, Seconds}]), <<"+OK\r\n">>;
redis_do(T, [<<"SET">>, K, V | _]) -> ets:insert(T, {K, V}), <<"+OK\r\n">>;
redis_do(T, [<<"GET">>, K]) -> case ets:lookup(T, K) of [{_, V}] -> bulk(V); _ -> <<"$-1\r\n">> end;
redis_do(T, [<<"DEL">> | Ks]) -> [ets:delete(T, K) || K <- Ks], <<":1\r\n">>;
redis_do(T, [<<"SADD">>, K, V]) ->
    Old = case ets:lookup(T, K) of [{_, L}] -> L; _ -> [] end,
    ets:insert(T, {K, [V | Old]}), <<":1\r\n">>;
redis_do(T, [<<"SMEMBERS">>, K]) ->
    L = case ets:lookup(T, K) of [{_, X}] -> X; _ -> [] end,
    [<<"*">>, integer_to_binary(length(L)), <<"\r\n">> | [bulk(V) || V <- L]];

redis_do(T, [<<"STRLEN">>, K]) -> [{_, V}] = ets:lookup(T, K), [<<":">>, integer_to_binary(byte_size(V)), <<"\r\n">>];
redis_do(T, [<<"TTL">>, K]) -> case ets:lookup(T, {ttl, K}) of [{_, Seconds}] -> [<<":">>, Seconds, <<"\r\n">>]; _ -> <<":-1\r\n">> end;
%% (two keys at a time, whatever COUNT says; the cursor is how many were given)
redis_do(T, [<<"SCAN">>, Cursor, <<"MATCH">>, Pattern | _]) ->
    Start = binary:part(Pattern, 0, byte_size(Pattern) - 1),
    All = lists:sort([K || {K, _} <- ets:tab2list(T), is_binary(K), binary:longest_common_prefix([K, Start]) =:= byte_size(Start)]),
    From = binary_to_integer(Cursor),
    Keys = lists:sublist(All, From + 1, 2),
    Next = case From + 2 >= length(All) of true -> <<"0">>; false -> integer_to_binary(From + 2) end,
    [<<"*2\r\n">>, bulk(Next), <<"*">>, integer_to_binary(length(Keys)), <<"\r\n">> | [bulk(K) || K <- Keys]].

bulk(V) -> [<<"$">>, integer_to_binary(byte_size(V)), <<"\r\n">>, V, <<"\r\n">>].
