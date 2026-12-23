%% What the services need from the machine: mail over SMTP, HTTP to servers that the app
%% itself names (S3), Redis, and the local clock. Shared in part with lyn-erlang.
-module(lyn_service_ffi).

-export([mime/4, smtp_send/10, http/5, post/4, get/2, s3/8, redis/2, redis_all/2, local_time/0, local_at/1, local_to_unix/5, day_after/3, kv_add/2]).

text(F, A) -> unicode:characters_to_binary(io_lib:format(F, A)).

reason(B) when is_binary(B) -> B;
reason({smtp_error, B}) when is_binary(B) -> B;
reason({invalid_mail_header, _}) -> <<"A mail header holds a line break or control character">>;
reason({invalid_mail_address, _}) -> <<"Not a mail address">>;
reason(password_without_tls) -> <<"A password is not sent without TLS">>;
reason({unknown_tls_mode, M}) -> text("TLS mode is starttls, implicit or none, not ~ts", [M]);
reason(R) -> text("~0p", [R]).

guarded(Fun) ->
    try Fun()
    catch
        error:{badmatch, {error, R}} -> {error, reason(R)};
        _:R -> {error, reason(R)}
    end.

ok({ok, V}) -> V;
ok({error, Reason}) -> error(Reason).

%% true when the key is new; two callers at once never both get true
kv_add(Key, Val) ->
    _ = lyn_beam_ffi:kv_get(Key),
    ets:insert_new(lyn_global_store, {Key, Val}).

local_time() ->
    {{Y, Mo, D}, {H, Mi, _}} = calendar:local_time(),
    {Y, Mo, D, H, Mi, calendar:day_of_the_week(Y, Mo, D) rem 7}.

local_at(Unix) ->
    {{Y, Mo, D}, {H, Mi, _}} = calendar:system_time_to_local_time(Unix, second),
    {Y, Mo, D, H, Mi, calendar:day_of_the_week(Y, Mo, D) rem 7}.

local_to_unix(Y, Mo, D, H, Mi) ->
    case calendar:local_time_to_universal_time_dst({{Y, Mo, D}, {H, Mi, 0}}) of
        [Utc | _] -> {ok, calendar:datetime_to_gregorian_seconds(Utc) - 62167219200};
        [] -> {error, nil}
    end.

day_after(Y, Mo, D) ->
    Days = calendar:date_to_gregorian_days(Y, Mo, D) + 1,
    {Y2, Mo2, D2} = calendar:gregorian_days_to_date(Days),
    {Y2, Mo2, D2, calendar:day_of_the_week(Y2, Mo2, D2) rem 7}.

%% --- Mail -----------------------------------------------------------------

mime(From, To, Subject, Text) ->
    guarded(fun() -> {ok, format_message(From, To, Subject, Text)} end).

%% TLS mode: `starttls`, `implicit` (port 465) or `none`. The server's certificate is checked against its name,
%% and a password is never sent without TLS.
smtp_send(Host0, Port, Mode, User, Pass, CaFile, From0, To0, Mime, TimeoutMs) ->
    guarded(fun() ->
        {ok, _} = application:ensure_all_started(ssl),
        Host = binary_to_list(Host0),
        Ca = CaFile,
        Plain = [binary, {active, false}, {send_timeout, TimeoutMs}],
        Login = case User of <<>> -> none; _ -> {User, Pass} end,
        From = address(From0),
        To = address(To0),
        Data = data_section(Mime),
        Conn = case Mode of
            <<"implicit">> -> {ssl, ok(ssl:connect(Host, Port, Plain ++ tls_options(Host, Ca), TimeoutMs))};
            <<"starttls">> -> {gen_tcp, ok(gen_tcp:connect(Host, Port, Plain, TimeoutMs))};
            <<"none">> when Login =/= none -> error(password_without_tls);
            <<"none">> -> {gen_tcp, ok(gen_tcp:connect(Host, Port, Plain, TimeoutMs))};
            _ -> error({unknown_tls_mode, Mode})
        end,
        {ok, sent} = smtp_session(Conn, Mode, Host, Ca, Login, From, To, Data),
        {ok, nil}
    end).

smtp_session({Mod0, Sock0}, Mode, Host, Ca, Login, From, To, Data) ->
    try
        _ = smtp_reply(Mod0, Sock0),
        smtp_cmd(Mod0, Sock0, <<"EHLO localhost">>),
        {Mod, Sock} = case Mode of
            <<"starttls">> ->
                %% smtp_reply takes exactly one answer: text sent ahead of the TLS handshake is an error, not an answer
                smtp_cmd(Mod0, Sock0, <<"STARTTLS">>),
                Tls = ok(ssl:connect(Sock0, tls_options(Host, Ca), 10000)),
                smtp_cmd(ssl, Tls, <<"EHLO localhost">>),
                {ssl, Tls};
            _ ->
                {Mod0, Sock0}
        end,
        _ = case Login of
            {User, Pass} -> smtp_cmd(Mod, Sock, <<"AUTH PLAIN ", (base64:encode(<<0, User/binary, 0, Pass/binary>>))/binary>>);
            none -> ok
        end,
        smtp_cmd(Mod, Sock, <<"MAIL FROM:<", From/binary, ">">>),
        smtp_cmd(Mod, Sock, <<"RCPT TO:<", To/binary, ">">>),
        smtp_cmd(Mod, Sock, <<"DATA">>),
        ok = Mod:send(Sock, Data),
        _ = smtp_reply(Mod, Sock),
        _ = try smtp_cmd(Mod, Sock, <<"QUIT">>) catch _:_ -> ok end,
        _ = Mod:close(Sock),
        {ok, sent}
    after
        _ = try Mod0:close(Sock0) catch _:_ -> ok end
    end.

smtp_cmd(Mod, Sock, Line) ->
    ok = Mod:send(Sock, <<Line/binary, "\r\n">>),
    smtp_reply(Mod, Sock).

%% One whole answer, which may have several lines (`250-...` up to `250 ...`)
smtp_reply(Mod, Sock) -> smtp_reply(Mod, Sock, <<>>).
smtp_reply(Mod, Sock, Buf) when byte_size(Buf) < 65536 ->
    case re:run(Buf, <<"^(?:[0-9]{3}-[^\\n]*\\n)*([0-9])[0-9]{2}(?: [^\\n]*)?\\r?\\n">>, [{capture, all, binary}]) of
        {match, [Whole, Class]} when byte_size(Whole) =:= byte_size(Buf) ->
            case Class =:= <<"2">> orelse Class =:= <<"3">> of
                true -> ok;
                false -> error({smtp_error, string:trim(Buf)})
            end;
        {match, _} -> error(smtp_unexpected_data);
        nomatch -> smtp_reply(Mod, Sock, <<Buf/binary, (ok(Mod:recv(Sock, 0, 10000)))/binary>>)
    end;
smtp_reply(_, _, _) -> error(smtp_answer_too_long).

%% The message as it goes over the wire: every line ends with CRLF, a line that starts with a dot gets another one,
%% and a lone dot ends it. No text in a message can end it early and go on with commands of its own.
data_section(Msg) ->
    Lines = re:split(Msg, <<"\\r\\n|\\r|\\n">>),
    iolist_to_binary([[case L of <<".", _/binary>> -> [<<".">>, L]; _ -> L end, <<"\r\n">>] || L <- Lines] ++ [<<".\r\n">>]).

%% The bare address of `Name <address>` or `address`
address(Value) ->
    Addr = case re:run(Value, <<"<([^<>]*)>\\s*\\z">>, [{capture, [1], binary}]) of
        {match, [A]} -> A;
        nomatch -> string:trim(Value, both, " ")
    end,
    case re:run(Addr, <<"^[^\\x00-\\x20\\x7f<>,;]+\\z">>) of
        nomatch -> error({invalid_mail_address, Value});
        _ -> Addr
    end.

format_message(From, To, Subject, Text) ->
    Addr = address(From),
    Domain = lists:last(binary:split(<<"localhost@", Addr/binary>>, <<"@">>, [global])),
    Headers = [
        {<<"From">>, mailbox(From)},
        {<<"To">>, mailbox(To)},
        {<<"Subject">>, encoded(header_text(Subject))},
        {<<"Date">>, list_to_binary(httpd_util:rfc1123_date(calendar:local_time()))},
        {<<"Message-ID">>, <<"<", (binary:encode_hex(crypto:strong_rand_bytes(16)))/binary, "@", Domain/binary, ">">>},
        {<<"MIME-Version">>, <<"1.0">>},
        {<<"Content-Type">>, <<"text/plain; charset=utf-8">>},
        {<<"Content-Transfer-Encoding">>, <<"base64">>}
    ],
    iolist_to_binary([[[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- Headers], <<"\r\n">>, wrap76(base64:encode(Text))]).

mailbox(Value) ->
    Addr = address(Value),
    case re:run(header_text(Value), <<"^\\s*(.*?)\\s*<[^<>]*>\\s*\\z">>, [{capture, [1], binary}]) of
        {match, [Name]} when Name =/= <<>> -> <<(encoded(string:trim(Name, both, "\"")))/binary, " <", Addr/binary, ">">>;
        _ -> <<"<", Addr/binary, ">">>
    end.

%% A line break in a header would start another header: such a message isn't sent
header_text(V) ->
    case re:run(V, <<"[\\x00-\\x08\\x0a-\\x1f\\x7f]">>) of
        nomatch -> V;
        _ -> error({invalid_mail_header, V})
    end.

%% RFC 2047 for anything but plain words
encoded(V) ->
    case re:run(V, <<"^[A-Za-z0-9 .!?'&/+_-]{0,60}\\z">>) of
        nomatch -> iolist_to_binary(lists:join(<<"\r\n ">>, [<<"=?UTF-8?B?", (base64:encode(P))/binary, "?=">> || P <- pieces(V)]));
        _ -> V
    end.

pieces(V) ->
    case string:length(V) > 10 of
        true -> [unicode:characters_to_binary(string:slice(V, 0, 10)) | pieces(unicode:characters_to_binary(string:slice(V, 10)))];
        false -> [V]
    end.

wrap76(<<L:76/binary, R/binary>>) when R =/= <<>> -> [L, <<"\r\n">> | wrap76(R)];
wrap76(L) -> [L].


%% --- HTTP -----------------------------------------------------------------

%% For an address from the app's own settings, never for one that a visitor gives.
%% Redirects aren't followed; certificates are checked.
http(Method, Url, Headers, Body, CaFile) ->
    http(Method, Url, Headers, Body, CaFile, 30000).

post(Url, Headers, Body, TimeoutMs) ->
    case http(<<"POST">>, Url, Headers, Body, <<>>, TimeoutMs) of
        {ok, {Status, Answer}} -> {ok, {Status, lyn_beam_ffi:bytes_as_text(Answer)}};
        Failed -> Failed
    end.

get(Url, Headers) -> http(<<"GET">>, Url, Headers, <<>>, <<>>, 15000).

http(Method, Url, Headers, Body, CaFile, TimeoutMs) ->
    guarded(fun() ->
        {ok, _} = application:ensure_all_started([inets, ssl]),
        #{scheme := Scheme, host := Host} = uri_string:parse(Url),
        Hdrs = [{binary_to_list(K), binary_to_list(V)} || {K, V} <- Headers],
        Verb = list_to_existing_atom(string:lowercase(binary_to_list(Method))),
        Req = case lists:member(Verb, [get, head, delete]) of
            true -> {binary_to_list(Url), Hdrs};
            false -> {binary_to_list(Url), Hdrs, binary_to_list(proplists:get_value(<<"content-type">>, Headers, <<"application/octet-stream">>)), Body}
        end,
        Tls = case Scheme of
            <<"https">> -> [{ssl, tls_options(binary_to_list(Host), CaFile)}];
            <<"http">> -> []
        end,
        case httpc:request(Verb, Req, [{timeout, TimeoutMs}, {connect_timeout, 10000}, {autoredirect, false} | Tls], [{body_format, binary}]) of
            {ok, {{_, Status, _}, _, Answer}} -> {ok, {Status, Answer}};
            {error, R} -> {error, reason(R)}
        end
    end).

tls_options(Host, CaFile) ->
    Ca = case CaFile of
        <<>> -> {cacerts, public_key:cacerts_get()};
        _ -> {cacertfile, binary_to_list(CaFile)}
    end,
    [{verify, verify_peer}, {depth, 10}, Ca, {server_name_indication, Host},
     {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}].

%% --- S3 -------------------------------------------------------------------

%% Endpoint without a slash at the end; Path is encoded and starts with a slash.
s3(Method, Endpoint, Path, Payload, Region, AccessKey, SecretKey, CaFile) ->
    guarded(fun() ->
        Url = <<Endpoint/binary, Path/binary>>,
        #{host := Name} = U = uri_string:parse(Url),
        %% The signed host is the one in the Host header, with its port
        Host = case U of
            #{port := P} when is_integer(P) -> <<Name/binary, ":", (integer_to_binary(P))/binary>>;
            _ -> Name
        end,
        http(Method, Url, s3_sigv4_headers(Method, Host, Path, Payload, Region, {AccessKey, SecretKey}), Payload, CaFile)
    end).

s3_sigv4_headers(Method, Host, Path, Payload, Region, {AccessKey, SecretKey}) ->
    {{Y, Mo, D}, {H, Mi, S}} = calendar:universal_time(),
    DateStamp = iolist_to_binary(io_lib:format("~4..0B~2..0B~2..0B", [Y, Mo, D])),
    AmzDate = iolist_to_binary(io_lib:format("~sT~2..0B~2..0B~2..0BZ", [DateStamp, H, Mi, S])),
    PayloadHash = hex(crypto:hash(sha256, Payload)),
    CanonHeaders = <<"host:", Host/binary, "\nx-amz-content-sha256:", PayloadHash/binary, "\nx-amz-date:", AmzDate/binary, "\n">>,
    SignedHeaders = <<"host;x-amz-content-sha256;x-amz-date">>,
    CanonReq = <<Method/binary, "\n", Path/binary, "\n\n", CanonHeaders/binary, "\n", SignedHeaders/binary, "\n", PayloadHash/binary>>,
    Scope = <<DateStamp/binary, "/", Region/binary, "/s3/aws4_request">>,
    StrToSign = <<"AWS4-HMAC-SHA256\n", AmzDate/binary, "\n", Scope/binary, "\n", (hex(crypto:hash(sha256, CanonReq)))/binary>>,
    KDate = crypto:mac(hmac, sha256, <<"AWS4", SecretKey/binary>>, DateStamp),
    KReg = crypto:mac(hmac, sha256, KDate, Region),
    KSvc = crypto:mac(hmac, sha256, KReg, <<"s3">>),
    KSign = crypto:mac(hmac, sha256, KSvc, <<"aws4_request">>),
    Sig = hex(crypto:mac(hmac, sha256, KSign, StrToSign)),
    Auth = <<"AWS4-HMAC-SHA256 Credential=", AccessKey/binary, "/", Scope/binary, ", SignedHeaders=", SignedHeaders/binary, ", Signature=", Sig/binary>>,
    [{<<"x-amz-date">>, AmzDate}, {<<"x-amz-content-sha256">>, PayloadHash}, {<<"authorization">>, Auth}].

hex(B) -> string:lowercase(binary:encode_hex(B)).

%% --- Redis ----------------------------------------------------------------

%% One command on one connection: redis://[user[:password]@]host[:port][/db], or rediss:// for TLS.
%% The answer is a list of texts: one for a value, none for "nothing there".
redis(Url, Args) ->
    case redis_all(Url, [Args]) of
        {ok, [Answer]} -> {ok, Answer};
        Failed -> Failed
    end.

%% Several commands on one connection; the first that is refused ends it
redis_all(Url, Commands) ->
    guarded(fun() ->
        #{scheme := Scheme, host := Host0} = U = uri_string:parse(Url),
        Host = binary_to_list(Host0),
        Port = maps:get(port, U, 6379),
        Opts = [binary, {active, false}, {packet, line}, {buffer, 65536}, {send_timeout, 3000}],
        {Mod, Set, Sock} = case Scheme of
            <<"redis">> -> {gen_tcp, inet, ok(gen_tcp:connect(Host, Port, Opts, 3000))};
            <<"rediss">> ->
                {ok, _} = application:ensure_all_started(ssl),
                {ssl, ssl, ok(ssl:connect(Host, Port, Opts ++ tls_options(Host, <<>>), 3000))}
        end,
        Ask = fun(Cmd) ->
            ok = Mod:send(Sock, resp(Cmd)),
            redis_read(Mod, Set, Sock)
        end,
        try
            case binary:split(maps:get(userinfo, U, <<>>), <<":">>) of
                [<<>>] -> ok;
                [Pass] -> {ok, _} = Ask([<<"AUTH">>, uri_string:percent_decode(Pass)]);
                [<<>>, Pass] -> {ok, _} = Ask([<<"AUTH">>, uri_string:percent_decode(Pass)]);
                [User, Pass] -> {ok, _} = Ask([<<"AUTH">>, uri_string:percent_decode(User), uri_string:percent_decode(Pass)])
            end,
            case string:trim(maps:get(path, U, <<>>), leading, "/") of
                <<>> -> ok;
                Db -> {ok, _} = Ask([<<"SELECT">>, Db])
            end,
            {ok, [case Ask(Args) of {ok, V} -> V; {error, Why} -> error(Why) end || Args <- Commands]}
        after
            Mod:close(Sock)
        end
    end).

resp(Args) ->
    [<<"*">>, integer_to_binary(length(Args)), <<"\r\n">> |
     [[<<"$">>, integer_to_binary(byte_size(A)), <<"\r\n">>, A, <<"\r\n">>] || A <- Args]].

redis_read(Mod, Set, Sock) ->
    Got = ok(Mod:recv(Sock, 0, 3000)),
    Line = binary:part(Got, 0, byte_size(Got) - 2),
    case Line of
        <<"+", V/binary>> -> {ok, [V]};
        <<":", V/binary>> -> {ok, [V]};
        <<"-", V/binary>> -> {error, V};
        <<"$-1">> -> {ok, []};
        <<"$", N/binary>> ->
            Size = binary_to_integer(N),
            ok = Set:setopts(Sock, [{packet, raw}]),
            <<V:Size/binary, "\r\n">> = ok(Mod:recv(Sock, Size + 2, 3000)),
            ok = Set:setopts(Sock, [{packet, line}]),
            {ok, [V]};
        <<"*-1">> -> {ok, []};
        <<"*", N/binary>> ->
            {ok, lists:append([begin {ok, V} = redis_read(Mod, Set, Sock), V end || _ <- lists:seq(1, binary_to_integer(N))])}
    end.
