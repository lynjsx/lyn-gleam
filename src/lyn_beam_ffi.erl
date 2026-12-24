-module(lyn_beam_ffi).
-export([
    otp_release/0,
    priv_dir/0, attempt/1, alone/1,
    
    %% ETS global store & process-local request dictionary
    kv_get/1, kv_put/2, kv_del/1, kv_keys_prefix/1, kv_clear_prefix/1,
    pdict_get/1, pdict_put/2, pdict_del/1,
    %% Native OTP crypto (CSPRNG, SHA-256, HMAC, PBKDF2, Ed25519, Base64URL, constant-time eq)
    random_bytes/1, random_hex/1,
    sha256_bin/1, sha256_hex/1,
    hmac_sha256_bin/2, hmac_sha256_hex/2, hmac_sha256_b64url/2,
    pbkdf2_sha256_hex/4,
    ed25519_keygen/0, ed25519_sign/2, ed25519_verify/3,
    constant_time_eq/2,
    b64_encode/1, b64_decode/1, b64url_encode/1, b64url_decode/1,
    hex_encode/1, hex_decode/1,
    %% Filesystem, symlinks, permissions, env, clock, dates
    read_file_bin/1, read_file_utf8/1, write_file_bin/2, write_file_utf8/2,
    append_file_utf8/2, write_private_file/2, file_mode/1,
    file_exists/1, is_dir/1, is_file/1, is_symlink/1,
    mkdir_p/1, rm_rf/1, list_dir/1, file_mtime/1, file_size/1, realpath/1,
    cwd/0, env_get/1, env_set/2, env_unset/1, env_all/0,
    now_sec/0, now_ms/0, now_us/0, clock/0, next_number/0, memory_mb/0, utf8_prefix/2, date_iso/0, date_add_days/1, date_add_days_from/2,
    day_of_week/1, datetime_iso/0, migration_time/1, walk_files/1, iso_time/1, function_name/1, delete_file/1, amz_date/0,
    %% Raw TCP client + DNS
    tcp_exchange/3, dns_lookup_ips/1, url_host/1,
    %% Process / CLI / Node runner / Dynamic BEAM app bootstrap
    cli_args/0, run_exec/3, run_in/3, has_program/1, read_stdin_line/0, read_stdin_bytes/1,
    write_stdout/1, write_stderr/1, sleep_ms/1, halt_code/1,
    load_beam_dir/1, call_dynamic_boot/4, call_dynamic_fn/3,
    ensure/2, ensure_ok/2, ip_in_range/2, is_ip/1,
    %% Fast helpers
    regex_match/2, regex_replace_all/3, regex_find_all/2, regex_replace_with/3, cut/2, replace_any/3,
    float_format2/1, int_to_hex_byte/1, bin_byte_list/1, bin_from_bytes/1,
    bin_size/1, bin_slice/3, bin_concat/1, bin_split/2, bin_split_once/2,
    utf8_from_bin/1, bin_from_utf8/1,
    codepoint_to_utf8/1, utf8_codepoints/1, latin1/1, text_lines/1, without_blanks/1, fill/2, bytes_as_text/1,
    write_new_file/2, replace_file/2, locked/2
]).

-include_lib("kernel/include/file.hrl").

%% ============================================================================
%% 1. ETS Global Store & Process Dictionary
%% ============================================================================

ensure_ets() ->
    case ets:whereis(lyn_global_store) of
        undefined ->
            try ets:new(lyn_global_store, [named_table, public, ordered_set, {read_concurrency, true}])
            catch error:badarg -> ok
            end;
        _ -> ok
    end.

kv_get(Key) ->
    ensure_ets(),
    case ets:lookup(lyn_global_store, Key) of
        [{_, Val}] -> {ok, Val};
        [] -> {error, nil}
    end.

kv_put(Key, Val) ->
    ensure_ets(),
    ets:insert(lyn_global_store, {Key, Val}),
    nil.

kv_del(Key) ->
    ensure_ets(),
    ets:delete(lyn_global_store, Key),
    nil.

kv_keys_prefix(Prefix) ->
    ensure_ets(),
    First = case ets:member(lyn_global_store, Prefix) of
        true -> [Prefix];
        false -> []
    end,
    First ++ keys_after(Prefix, Prefix, byte_size(Prefix)).

%% (the keys are in order, so those with the prefix are side by side: the others, and
%% every value, stay where they are)
keys_after(Key, Prefix, Len) ->
    case ets:next(lyn_global_store, Key) of
        <<Prefix:Len/binary, _/binary>> = Next -> [Next | keys_after(Next, Prefix, Len)];
        _ -> []
    end.

kv_clear_prefix(Prefix) ->
    Keys = kv_keys_prefix(Prefix),
    lists:foreach(fun(K) -> ets:delete(lyn_global_store, K) end, Keys),
    nil.

pdict_get(Key) ->
    case erlang:get({lyn_req, Key}) of
        undefined -> {error, nil};
        Val -> {ok, Val}
    end.

pdict_put(Key, Val) ->
    erlang:put({lyn_req, Key}, Val),
    nil.

pdict_del(Key) ->
    erlang:erase({lyn_req, Key}),
    nil.

%% ============================================================================
%% 2. Native OTP :crypto
%% ============================================================================

random_bytes(N) when N >= 0 ->
    crypto:strong_rand_bytes(N).

random_hex(N) when N >= 0 ->
    hex_encode(crypto:strong_rand_bytes(N)).

sha256_bin(Data) ->
    crypto:hash(sha256, Data).

sha256_hex(Data) ->
    hex_encode(crypto:hash(sha256, Data)).

hmac_sha256_bin(Key, Data) ->
    crypto:mac(hmac, sha256, Key, Data).

hmac_sha256_hex(Key, Data) ->
    hex_encode(crypto:mac(hmac, sha256, Key, Data)).

hmac_sha256_b64url(Key, Data) ->
    b64url_encode(crypto:mac(hmac, sha256, Key, Data)).

pbkdf2_sha256_hex(Pass, Salt, Iter, KeyLen) ->
    hex_encode(crypto:pbkdf2_hmac(sha256, Pass, Salt, Iter, KeyLen)).

ed25519_keygen() ->
    {Pub, Priv} = crypto:generate_key(eddsa, ed25519),
    {b64url_encode(Priv), b64url_encode(Pub)}.

ed25519_sign(Msg, PrivB64) ->
    case b64url_decode(PrivB64) of
        {ok, Priv} ->
            Sig = crypto:sign(eddsa, none, Msg, [Priv, ed25519]),
            {ok, b64url_encode(Sig)};
        _ ->
            {error, <<"Invalid Ed25519 private key">>}
    end.

ed25519_verify(Msg, SigB64, PubB64) ->
    case {b64url_decode(SigB64), b64url_decode(PubB64)} of
        {{ok, Sig}, {ok, Pub}} ->
            try crypto:verify(eddsa, none, Msg, Sig, [Pub, ed25519])
            catch _:_ -> false
            end;
        _ ->
            false
    end.

constant_time_eq(A, B) ->
    case byte_size(A) =:= byte_size(B) of
        false -> false;
        true -> crypto:hash_equals(A, B)
    end.

b64_encode(Bin) ->
    base64:encode(Bin).

b64_decode(Str) ->
    try {ok, base64:decode(Str)}
    catch _:_ -> {error, <<"Invalid base64">>}
    end.

b64url_encode(Bin) ->
    B = base64:encode(Bin),
    B1 = binary:replace(B, <<"+">>, <<"-">>, [global]),
    B2 = binary:replace(B1, <<"/">>, <<"_">>, [global]),
    binary:replace(B2, <<"=">>, <<>>, [global]).

b64url_decode(Str) ->
    S1 = binary:replace(Str, <<"-">>, <<"+">>, [global]),
    S2 = binary:replace(S1, <<"_">>, <<"/">>, [global]),
    Pad = case byte_size(S2) rem 4 of
        0 -> <<>>;
        2 -> <<"==">>;
        3 -> <<"=">>;
        _ -> <<"invalid">>
    end,
    case Pad of
        <<"invalid">> -> {error, <<"Invalid base64url">>};
        _ -> b64_decode(<<S2/binary, Pad/binary>>)
    end.

hex_encode(Bin) ->
    list_to_binary([io_lib:format("~2.16.0b", [B]) || <<B>> <= Bin]).

hex_decode(Hex) ->
    try
        List = binary_to_list(Hex),
        {ok, hex_decode_list(List, [])}
    catch _:_ ->
        {error, <<"Invalid hex">>}
    end.

hex_decode_list([], Acc) -> list_to_binary(lists:reverse(Acc));
hex_decode_list([H1, H2 | T], Acc) ->
    B = list_to_integer([H1, H2], 16),
    hex_decode_list(T, [B | Acc]).

%% ============================================================================
%% 3. Filesystem, Realpath, Permissions, Env & Clock
%% ============================================================================

to_list(B) when is_binary(B) -> unicode:characters_to_list(B);
to_list(L) when is_list(L) -> L.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).

read_file_bin(Path) ->
    case file:read_file(to_list(Path)) of
        {ok, Bin} -> {ok, Bin};
        {error, R} -> {error, to_bin(file:format_error(R))}
    end.

read_file_utf8(Path) ->
    read_file_bin(Path).

write_file_bin(Path, Bin) ->
    write(to_list(Path), Bin, []).

%% Makes the folder too. Where nothing can be written, that is an error to report.
write(P, Data, Modes) ->
    case filelib:ensure_dir(P) of
        ok ->
            case file:write_file(P, Data, Modes) of
                ok -> {ok, nil};
                {error, R} -> {error, to_bin(file:format_error(R))}
            end;
        {error, R} -> {error, to_bin(file:format_error(R))}
    end.

write_file_utf8(Path, Str) ->
    write_file_bin(Path, Str).

append_file_utf8(Path, Str) ->
    write(to_list(Path), Str, [append]).

write_private_file(Path, Str) ->
    P = to_list(Path),
    case write(P, Str, []) of
        {ok, nil} ->
            _ = file:change_mode(P, 8#0600),
            {ok, nil};
        Error -> Error
    end.

file_mode(Path) ->
    case file:read_file_info(to_list(Path)) of
        {ok, #file_info{mode = M}} -> {ok, M band 8#0777};
        {error, R} -> {error, to_bin(file:format_error(R))}
    end.

file_exists(Path) ->
    case file:read_link_info(to_list(Path)) of
        {ok, _} -> true;
        _ -> false
    end.

is_dir(Path) -> filelib:is_dir(to_list(Path)).
is_file(Path) ->
    case file:read_file_info(to_list(Path), [raw]) of
        {ok, #file_info{type = regular}} -> true;
        _ -> false
    end.

is_symlink(Path) ->
    case file:read_link_info(to_list(Path)) of
        {ok, #file_info{type = symlink}} -> true;
        _ -> false
    end.

mkdir_p(Path) ->
    P = to_list(Path),
    case filelib:ensure_dir(filename:join(P, "x")) of
        ok -> {ok, nil};
        {error, R} -> {error, to_bin(file:format_error(R))}
    end.

rm_rf(Path) ->
    P = to_list(Path),
    _ = file:del_dir_r(P),
    nil.

list_dir(Path) ->
    case file:list_dir(to_list(Path)) of
        {ok, Names} -> {ok, [to_bin(N) || N <- lists:sort(Names)]};
        {error, R} -> {error, to_bin(file:format_error(R))}
    end.

file_mtime(Path) ->
    case file:read_file_info(to_list(Path), [{time, posix}]) of
        {ok, #file_info{mtime = M}} -> M;
        _ -> 0
    end.

file_size(Path) ->
    case file:read_file_info(to_list(Path)) of
        {ok, #file_info{size = S}} -> S;
        _ -> 0
    end.

realpath(Path) ->
    P = filename:absname(to_list(Path)),
    to_bin(resolve_real(P, 0)).

resolve_real(Path, Depth) when Depth > 20 -> Path;
resolve_real(Path, Depth) ->
    Parts = filename:split(Path),
    resolve_parts(Parts, "", Depth).

resolve_parts([], Acc, _Depth) ->
    case Acc of "" -> "/"; _ -> Acc end;
resolve_parts(["/" | Rest], "", Depth) ->
    resolve_parts(Rest, "/", Depth);
resolve_parts(["." | Rest], Acc, Depth) ->
    resolve_parts(Rest, Acc, Depth);
resolve_parts([".." | Rest], Acc, Depth) ->
    Parent = case Acc of "/" -> "/"; _ -> filename:dirname(Acc) end,
    resolve_parts(Rest, Parent, Depth);
resolve_parts([Seg | Rest], Acc, Depth) ->
    Next = case Acc of "" -> Seg; "/" -> "/" ++ Seg; _ -> filename:join(Acc, Seg) end,
    case file:read_link(Next) of
        {ok, Target} ->
            Expanded = case filename:pathtype(Target) of
                absolute -> Target;
                _ -> filename:join(Acc, Target)
            end,
            RealTarget = resolve_real(Expanded, Depth + 1),
            resolve_parts(Rest, RealTarget, Depth + 1);
        _ ->
            resolve_parts(Rest, Next, Depth)
    end.

cwd() ->
    case file:get_cwd() of
        {ok, D} -> to_bin(D);
        _ -> <<".">>
    end.

env_get(Name) ->
    case os:getenv(to_list(Name)) of
        false -> {error, nil};
        Val -> {ok, to_bin(Val)}
    end.

env_set(Name, Val) ->
    os:putenv(to_list(Name), to_list(Val)),
    nil.

env_unset(Name) ->
    os:unsetenv(to_list(Name)),
    nil.

env_all() ->
    lists:map(fun(Entry) ->
        case string:split(Entry, "=", leading) of
            [K, V] -> {to_bin(K), to_bin(V)};
            [K] -> {to_bin(K), <<>>}
        end
    end, os:getenv()).

now_sec() -> erlang:system_time(second).
now_ms() -> erlang:system_time(millisecond).
now_us() -> erlang:monotonic_time(microsecond).

clock() ->
    {_, {H, M, S}} = calendar:local_time(),
    list_to_binary(io_lib:format("~2..0B:~2..0B:~2..0B", [H, M, S])).

next_number() ->
    ensure_ets(),
    ets:update_counter(lyn_global_store, lyn_next_number, 1, {lyn_next_number, 0}).

memory_mb() -> round(erlang:memory(total) / 10485.76) / 100.

utf8_prefix(Bytes, Limit) when byte_size(Bytes) =< Limit ->
    case unicode:characters_to_binary(Bytes) of
        Text when is_binary(Text) -> {ok, Text};
        _ -> {error, nil}
    end;
utf8_prefix(Bytes, Limit) ->
    case unicode:characters_to_binary(binary:part(Bytes, 0, Limit)) of
        Text when is_binary(Text) -> {ok, Text};
        {incomplete, Text, _} -> {ok, Text};
        _ -> {error, nil}
    end.

date_iso() ->
    {{Y, M, D}, _} = calendar:universal_time(),
    list_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [Y, M, D])).

function_name(F) when is_function(F) ->
    {module, M} = erlang:fun_info(F, module),
    {name, N} = erlang:fun_info(F, name),
    Name = atom_to_binary(N, utf8),
    {binary:replace(atom_to_binary(M, utf8), <<"@">>, <<"/">>, [global]),
     case Name of <<"-", _/binary>> -> <<>>; _ -> Name end};
function_name(_) -> {<<>>, <<>>}.

iso_time(Seconds) ->
    list_to_binary(calendar:system_time_to_rfc3339(Seconds, [{offset, "Z"}])).

walk_files(Dir0) ->
    Dir = to_list(Dir0),
    [to_bin(F) || Name <- filelib:wildcard("**", Dir), F <- [filename:join(Dir, Name)], filelib:is_regular(F)].

%% 2026_12_22_101500, a second after the newest one there when that one isn't older. Names of older versions
%% (20261222_101500_…) come before these, as their fifth character is a digit
migration_time(Names) ->
    Now = stamp(calendar:universal_time()),
    Stamps = [S || F <- Names, {match, [S]} <- [re:run(F, <<"^\\d{4}_\\d\\d_\\d\\d_\\d{6}(?=_)">>, [{capture, first, binary}])]],
    case lists:max([<<>> | Stamps]) of
        Newest when Newest >= Now -> second_after(Newest);
        _ -> Now
    end.

second_after(<<Y:4/binary, $_, Mo:2/binary, $_, D:2/binary, $_, H:2/binary, Mi:2/binary, S:2/binary>>) ->
    [Year, Month, Day, Hour, Minute, Second] = [binary_to_integer(N) || N <- [Y, Mo, D, H, Mi, S]],
    %% (a name made by hand may say a day or an hour that there isn't)
    Date = case calendar:valid_date(Year, Month, Day) of true -> {Year, Month, Day}; false -> {Year, max(1, min(12, Month)), 28} end,
    Seconds = calendar:datetime_to_gregorian_seconds({Date, {0, 0, 0}}) + Hour * 3600 + Minute * 60 + Second + 1,
    stamp(calendar:gregorian_seconds_to_datetime(Seconds)).

stamp({{Y, Mo, D}, {H, Mi, S}}) ->
    iolist_to_binary(io_lib:format("~4..0B_~2..0B_~2..0B_~2..0B~2..0B~2..0B", [Y, Mo, D, H, Mi, S])).

delete_file(Path) ->
    case file:delete(Path) of
        ok -> {ok, nil};
        {error, enoent} -> {ok, nil};
        {error, E} -> {error, unicode:characters_to_binary(file:format_error(E))}
    end.

date_add_days(Days) ->
    {Date, _} = calendar:universal_time(),
    G = calendar:date_to_gregorian_days(Date) + Days,
    {Y, M, D} = calendar:gregorian_days_to_date(G),
    list_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [Y, M, D])).

date_add_days_from(DateStr, Days) ->
    case parse_ymd(DateStr) of
        {ok, Date} ->
            G = calendar:date_to_gregorian_days(Date) + Days,
            {Y, M, D} = calendar:gregorian_days_to_date(G),
            list_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [Y, M, D]));
        error ->
            date_add_days(Days)
    end.

day_of_week(DateStr) ->
    case parse_ymd(DateStr) of
        {ok, Date} -> calendar:day_of_the_week(Date);
        error -> 1
    end.

parse_ymd(DateStr) ->
    case binary:split(DateStr, <<"-">>, [global]) of
        [Ys, Ms, Ds] ->
            try {ok, {binary_to_integer(Ys), binary_to_integer(Ms), binary_to_integer(Ds)}}
            catch _:_ -> error
            end;
        _ -> error
    end.

datetime_iso() ->
    {{Y, M, D}, {H, Mi, S}} = calendar:universal_time(),
    list_to_binary(io_lib:format("~4..0B-~2..0B-~2..0BT~2..0B:~2..0B:~2..0BZ", [Y, M, D, H, Mi, S])).

amz_date() ->
    {{Y, M, D}, {H, Mi, S}} = calendar:universal_time(),
    list_to_binary(io_lib:format("~4..0B~2..0B~2..0BT~2..0B~2..0B~2..0BZ", [Y, M, D, H, Mi, S])).

%% ============================================================================
%% 5. Raw TCP client + DNS (the server is in lyn_http_ffi.erl)
%% ============================================================================

tcp_exchange(HostBin, Port, Payload) ->
    case gen_tcp:connect(to_list(HostBin), Port, [binary, {active, false}, {packet, raw}], 3000) of
        {ok, Sock} ->
            ok = gen_tcp:send(Sock, Payload),
            Res = recv_all(Sock, <<>>),
            try gen_tcp:close(Sock) catch _:_ -> ok end,
            {ok, Res};
        {error, R} ->
            {error, list_to_binary(io_lib:format("TCP connect failed: ~p", [R]))}
    end.

recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 1500) of
        {ok, Chunk} -> recv_all(Sock, <<Acc/binary, Chunk/binary>>);
        {error, closed} -> Acc;
        {error, timeout} -> Acc;
        _ -> Acc
    end.

%% (nothing for one that can't be read in only one way, such as with two @ or an escape in its host)
url_host(Url) ->
    case uri_string:parse(Url) of
        #{host := Host} when Host =/= <<>> ->
            case binary:match(Host, [<<"%">>, <<"@">>, <<"\\">>]) of nomatch -> {ok, Host}; _ -> {error, nil} end;
        _ -> {error, nil}
    end.

dns_lookup_ips(HostBin) ->
    Host = to_list(HostBin),
    V4 = case inet:getaddrs(Host, inet) of
        {ok, L4} -> [to_bin(inet:ntoa(A)) || A <- L4];
        _ -> []
    end,
    V6 = case inet:getaddrs(Host, inet6) of
        {ok, L6} -> [to_bin(inet:ntoa(A)) || A <- L6];
        _ -> []
    end,
    V4 ++ V6.

%% ============================================================================
%% 6. CLI, Exec, Dynamic BEAM Bootstrap, Regex & Binary Helpers
%% ============================================================================

cli_args() ->
    [to_bin(A) || A <- init:get_plain_arguments()].

run_exec(ExeBin, ArgsBins, StdinBin) ->
    Exe = case os:find_executable(to_list(ExeBin)) of
        false -> to_list(ExeBin);
        Found -> Found
    end,
    Args = [to_list(A) || A <- ArgsBins],
    %% If stdin provided, pass via temp file or pipe using sh
    case byte_size(StdinBin) of
        0 ->
            Port = open_port({spawn_executable, Exe}, [{args, Args}, binary, exit_status, stderr_to_stdout, use_stdio]),
            collect_port(Port, <<>>);
        _ ->
            Tmp = filename:join(os:getenv("TMPDIR", "/tmp"), "lyn_in_" ++ binary_to_list(random_hex(16))),
            {ok, File} = file:open(Tmp, [write, exclusive, raw]),
            ok = file:change_mode(Tmp, 8#600),
            ok = file:write(File, StdinBin),
            ok = file:close(File),
            Cmd = lists:flatten([quote_sh(Exe) | [" " ++ quote_sh(A) || A <- Args]] ++ [" < " ++ quote_sh(Tmp)]),
            Port = open_port({spawn_executable, "/bin/sh"}, [{args, ["-c", Cmd]}, binary, exit_status, stderr_to_stdout, use_stdio]),
            Res = collect_port(Port, <<>>),
            _ = file:delete(Tmp),
            Res
    end.

quote_sh(S) ->
    "'" ++ lists:flatten([case C of $' -> "'\\''"; _ -> [C] end || C <- S]) ++ "'".

collect_port(Port, Acc) ->
    receive
        {Port, {data, Data}} -> collect_port(Port, <<Acc/binary, Data/binary>>);
        {Port, {exit_status, Code}} -> {Code, Acc}
    after 30000 ->
        try port_close(Port) catch _:_ -> ok end,
        {124, <<"Command timed out">>}
    end.

read_stdin_line() ->
    case io:get_line("") of
        eof -> {error, nil};
        {error, _} -> {error, nil};
        Data -> {ok, to_bin(Data)}
    end.

read_stdin_bytes(N) ->
    case io:get_chars("", N) of
        eof -> {error, nil};
        {error, _} -> {error, nil};
        Data -> {ok, to_bin(Data)}
    end.

write_stdout(Bin) ->
    io:put_chars(standard_io, Bin),
    nil.

write_stderr(Bin) ->
    io:put_chars(standard_error, Bin),
    nil.

sleep_ms(Ms) ->
    timer:sleep(Ms),
    nil.

halt_code(Code) ->
    erlang:halt(Code).

%% Adds a package's ebin folder to the code path. A package that is loaded already
%% (the framework itself, gleam_stdlib) is left alone: two copies would mix.
load_beam_dir(DirBin) ->
    Dir = to_list(DirBin),
    Package = filename:basename(filename:dirname(Dir)),
    Known = lists:any(fun(P) ->
        filename:basename(P) =:= "ebin" andalso filename:basename(filename:dirname(P)) =:= Package
    end, code:get_path()),
    case Known of
        true -> {ok, nil};
        false ->
            case code:add_pathz(Dir) of
                true -> {ok, nil};
                {error, R} -> {error, list_to_binary(io_lib:format("~p", [R]))}
            end
    end.

%% Runs a program in a folder, without a shell.
run_in(DirBin, ExeBin, ArgsBins) ->
    case os:find_executable(to_list(ExeBin)) of
        false -> {127, <<ExeBin/binary, " isn't installed">>};
        Exe ->
            Port = open_port({spawn_executable, Exe}, [{args, [to_list(A) || A <- ArgsBins]},
                {cd, to_list(DirBin)}, binary, exit_status, stderr_to_stdout, use_stdio]),
            collect_port(Port, <<>>)
    end.

%% Loads the module from this folder: another project of the same server may have one of the same name.
call_dynamic_boot(EbinBin, ModBin, AppId, ProjectDir) ->
    Mod = binary_to_atom(ModBin, utf8),
    File = filename:join(to_list(EbinBin), atom_to_list(Mod)),
    try
        Loaded = case code:is_loaded(Mod) of {file, F} when is_list(F) -> filename:rootname(F); _ -> none end,
        case Loaded =:= File of
            true -> ok;
            false -> code:purge(Mod), {module, Mod} = code:load_abs(File)
        end,
        case erlang:function_exported(Mod, boot, 2) of
            true -> Mod:boot(AppId, ProjectDir), {ok, nil};
            false -> {error, <<ModBin/binary, " needs `pub fn boot(app_id: String, project_dir: String) -> Nil`">>}
        end
    catch
        error:#{gleam_error := _, message := M, module := In, line := Line} ->
            {error, <<"The app's boot function stopped: ", M/binary, " (", In/binary, ", line ", (integer_to_binary(Line))/binary, ")">>};
        Class:Err:Stack ->
            {error, <<"The app's boot function stopped: ", (lyn_mask_ffi:failure(Class, Err, Stack))/binary>>}
    end.

call_dynamic_fn(ModBin, FnBin, ArgsList) ->
    Mod = binary_to_atom(ModBin, utf8),
    Fn = binary_to_atom(FnBin, utf8),
    try
        _ = code:ensure_loaded(Mod),
        {ok, apply(Mod, Fn, ArgsList)}
    catch
        Class:Err:Stack ->
            {error, <<"Call ", ModBin/binary, ":", FnBin/binary, " failed: ", (lyn_mask_ffi:failure(Class, Err, Stack))/binary>>}
    end.

regex_match(Str, Pattern) ->
    case re:run(Str, Pattern, [unicode]) of
        {match, _} -> true;
        _ -> false
    end.

regex_replace_all(Str, Pattern, Replacement) ->
    case re:replace(Str, Pattern, Replacement, [global, unicode, {return, binary}]) of
        Res when is_binary(Res) -> Res;
        _ -> Str
    end.

regex_find_all(Str, Pattern) ->
    case re:run(Str, Pattern, [global, unicode, {capture, all_but_first, binary}]) of
        {match, Groups} -> Groups;
        _ -> []
    end.

regex_replace_with(Str, Pattern, With) ->
    case re:run(Str, Pattern, [global, unicode, report_errors, {capture, all, index}]) of
        {match, Found} -> {ok, iolist_to_binary(replaced(Str, 0, Found, With))};
        nomatch -> {ok, Str};
        {error, _} -> {error, nil}
    end.

replaced(Str, From, [], _) -> [binary:part(Str, From, byte_size(Str) - From)];
replaced(Str, From, [[{S, L} | _] = Groups | Rest], With) ->
    Texts = [case G of {-1, _} -> <<>>; {At, Len} -> binary:part(Str, At, Len) end || G <- Groups],
    [binary:part(Str, From, S - From), With(Texts) | replaced(Str, S + L, Rest, With)].

cut(Text, Bytes) when byte_size(Text) =< Bytes -> Text;
cut(Text, Bytes) ->
    case unicode:characters_to_binary(binary:part(Text, 0, Bytes)) of
        {_, Whole, _} -> Whole;
        Whole -> Whole
    end.

replace_any(Text, These, By) ->
    case [T || T <- These, T =/= <<>>] of
        [] -> Text;
        Forms -> binary:replace(Text, Forms, By, [global])
    end.

float_format2(F) ->
    list_to_binary(io_lib:format("~.2f", [F])).

int_to_hex_byte(N) ->
    list_to_binary(io_lib:format("~2.16.0B", [N band 255])).

bin_byte_list(Bin) ->
    binary_to_list(Bin).

bin_from_bytes(List) ->
    list_to_binary(List).

bin_size(Bin) -> byte_size(Bin).

bin_slice(Bin, Start, Len) ->
    Size = byte_size(Bin),
    S = max(0, min(Start, Size)),
    L = max(0, min(Len, Size - S)),
    binary:part(Bin, S, L).

bin_concat(List) ->
    iolist_to_binary(List).

bin_split(Bin, Sep) ->
    binary:split(Bin, Sep, [global]).

bin_split_once(Bin, Sep) ->
    case binary:split(Bin, Sep) of
        [Before, After] -> {ok, {Before, After}};
        _ -> {error, nil}
    end.

utf8_from_bin(Bin) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        Res when is_binary(Res) -> {ok, Res};
        _ -> {error, <<"Invalid UTF-8">>}
    end.

bin_from_utf8(Str) -> Str.

latin1(Bin) -> unicode:characters_to_binary(Bin, latin1).

%% The lines of a text file. One that isn't UTF-8 is read as Latin-1, that line alone
text_lines(Bin) ->
    [case unicode:characters_to_binary(L) of L -> L; _ -> latin1(L) end || L <- binary:split(Bin, [<<"\r\n">>, <<"\n">>, <<"\r">>], [global])].

%% (`string.trim` takes U+0085 for one, which is a character of its own in many a Latin-1 file)
without_blanks(Text) -> string:trim(Text, both, " \t\v\f").

%% (half of a pair, `\ud83d` in JSON: what a page sends when it cut a text inside an emoji)
codepoint_to_utf8(Cp) when Cp >= 16#D800, Cp =< 16#DFFF -> <<16#FFFD/utf8>>;
codepoint_to_utf8(Cp) ->
    try unicode:characters_to_binary([Cp], utf8)
    catch _:_ -> <<>>
    end.

utf8_codepoints(Str) ->
    case unicode:characters_to_list(Str, utf8) of
        L when is_list(L) -> L;
        _ -> binary_to_list(Str)
    end.

ensure(Body, After) ->
    try Body() after After() end.

ensure_ok(Body, Undo) ->
    try Body()
    catch Class:Reason:Stack ->
        _ = Undo(),
        erlang:raise(Class, Reason, Stack)
    end.

has_program(Name) -> os:find_executable(to_list(Name)) =/= false.

is_ip(Text) ->
    case inet:parse_strict_address(to_list(Text)) of {ok, _} -> true; _ -> false end.

%% ::ffff:10.0.0.1 is the IPv4 address 10.0.0.1.
ip_bits(Text) ->
    case inet:parse_strict_address(to_list(Text)) of
        {ok, {A, B, C, D}} -> <<A, B, C, D>>;
        {ok, {0, 0, 0, 0, 0, 16#FFFF, G, H}} -> <<G:16, H:16>>;
        {ok, {A, B, C, D, E, F, G, H}} -> <<A:16, B:16, C:16, D:16, E:16, F:16, G:16, H:16>>;
        _ -> none
    end.

ip_in_range(Ip, Range) ->
    {Base, Len} = case binary:split(Range, <<"/">>) of
        [B, L] -> {B, try binary_to_integer(L) catch _:_ -> -1 end};
        [B] -> {B, all}
    end,
    case {ip_bits(Ip), ip_bits(Base)} of
        {X, Y} when is_binary(X), is_binary(Y), byte_size(X) =:= byte_size(Y) ->
            N = case Len of all -> bit_size(X); _ -> Len end,
            case N >= 0 andalso N =< bit_size(X) of
                true -> <<P:N/bits, _/bits>> = X, <<Q:N/bits, _/bits>> = Y, P =:= Q;
                false -> false
            end;
        _ -> false
    end.

attempt(Body) ->
    try {ok, Body()}
    catch
        Class:Reason:Stack -> {error, lyn_mask_ffi:failure(Class, Reason, Stack)}
    end.

%% As attempt/1, in a process of its own: what ends that one doesn't end this one
alone(Body) ->
    {Pid, Ref} = spawn_monitor(fun() -> exit({?MODULE, attempt(Body)}) end),
    receive
        {'DOWN', Ref, process, Pid, {?MODULE, Outcome}} -> Outcome;
        {'DOWN', Ref, process, Pid, Why} -> {error, lyn_mask_ffi:failure(exit, Why, [])}
    end.

%% The framework's own files, wherever it was started from.
priv_dir() ->
    Dir = case code:priv_dir(lyn_gleam) of
        {error, _} ->
            Ebin = filename:dirname(code:which(?MODULE)),
            filename:join(filename:dirname(Ebin), "priv");
        D -> D
    end,
    unicode:characters_to_binary(filename:absname(Dir)).

otp_release() -> list_to_binary(erlang:system_info(otp_release)).

%% Every key that is met is replaced by its value, in one pass over the text
fill(Text, []) -> Text;
fill(Text, Values) ->
    fill(Text, [K || {K, _} <- Values], maps:from_list(Values), []).

fill(Text, Keys, Values, Acc) ->
    case binary:match(Text, Keys) of
        nomatch -> iolist_to_binary(lists:reverse([Text | Acc]));
        {Pos, Len} ->
            <<Before:Pos/binary, Key:Len/binary, Rest/binary>> = Text,
            fill(Rest, Keys, Values, [maps:get(Key, Values), Before | Acc])
    end.

%% Text as it is; bytes that aren't UTF-8 are read as Latin-1
bytes_as_text(B) ->
    case unicode:characters_to_binary(B) of
        B -> B;
        _ -> unicode:characters_to_binary(B, latin1)
    end.

%% Makes a file only if there is none: of two that make it at once, one is told `exists`
write_new_file(Path, Data) ->
    P = to_list(Path),
    case filelib:ensure_dir(P) of
        ok ->
            case file:open(P, [write, exclusive, binary, raw]) of
                {ok, Fd} ->
                    Done = file:write(Fd, Data),
                    _ = file:close(Fd),
                    case Done of ok -> {ok, nil}; {error, R} -> {error, why(R)} end;
                {error, eexist} -> {error, <<"exists">>};
                {error, R} -> {error, why(R)}
            end;
        {error, R} -> {error, why(R)}
    end.

%% Nobody reads half of the new file: it takes the old one's place when it is whole
replace_file(Path, Data) ->
    P = to_list(Path),
    New = P ++ "." ++ binary_to_list(random_hex(6)) ++ ".tmp",
    case write(New, Data, []) of
        {ok, nil} ->
            case file:rename(New, P) of
                ok -> {ok, nil};
                {error, R} -> _ = file:delete(New), {error, why(R)}
            end;
        Failed -> Failed
    end.

why(R) -> to_bin(file:format_error(R)).

%% One at a time, for everybody in this program who asks with the same name
locked(Name, Fun) -> global:trans({{?MODULE, Name}, self()}, Fun, [node()]).
