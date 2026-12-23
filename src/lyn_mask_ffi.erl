%% The one place that takes secrets out of the messages that Studio and the Admin Console show or keep: the errors of a
%% database or a mail server can repeat the address they were given, password included. (What the profiler keeps of a
%% request goes through lyn/redact, by the names of its fields and columns.) Shared in large part with lyn-erlang.
%%
%% A text of any size and origin goes in: only its start is ever looked at.
-module(lyn_mask_ffi).

-export([message/1, secrets/1, urls/1, start/2, head/2, cut/2, cut/3, utf8/1, failure/3, stack/1]).

-define(MASK, <<"••••••••"/utf8>>).
-define(MESSAGE_CHARS, 1000).
%% More of a message than this isn't even looked at
-define(MESSAGE_BYTES, 65536).
-define(MIN_SECRET, 4).
%% Settings of Lyn's own that are secret, also when they are in the environment and not in .env
-define(OWN, [<<"APP_KEY">>, <<"SMTP_PASSWORD">>, <<"LYN_ADMIN_PASSWORD">>, <<"LYN_ADMIN_PASSWORD_HASH">>]).

%% What secrets/1 leaves of a message, at most 1,000 characters of it
message(Text) ->
    {Start, _} = start(Text, ?MESSAGE_BYTES),
    cut(secrets(Start), ?MESSAGE_CHARS).

%% What a call that failed says, for a log or an answer: Gleam's own message, else the class, the reason and where. The
%% stack, and the reason of an exit, hold the arguments of the call that failed, and a password may be among them: how
%% many there were is enough.
failure(error, #{gleam_error := _, message := M}, _) when is_binary(M) -> M;
failure(Class, Reason, Stack) ->
    Where = case stack(Stack) of
        [{M, F, A, L} | _] ->
            Line = case lists:keyfind(line, 1, L) of {line, N} -> [", line ", integer_to_list(N)]; false -> [] end,
            io_lib:format(" in ~ts:~ts/~p~s", [M, F, A, Line]);
        _ -> []
    end,
    %% (`~P`: a term of many megabytes isn't written out whole)
    utf8(unicode:characters_to_binary([io_lib:format("~p: ~0tP", [Class, bare(Reason, 5), 200]), Where])).

stack(Stack) -> [{M, F, number(A), L} || {M, F, A, L} <- Stack].

number(A) when is_list(A) -> length(A);
number(A) -> A.

%% A reason without the arguments of calls: {noproc, {gen_server, call, [pid, Message]}}, and stacks in it
bare(_, 0) -> '...';
bare({M, F, Args}, _) when is_atom(M), is_atom(F), is_list(Args) -> {M, F, length(Args)};
bare({M, F, Args, L}, _) when is_atom(M), is_atom(F), is_list(L) -> {M, F, number(Args), L};
bare(T, Deep) when is_tuple(T) -> list_to_tuple([bare(X, Deep - 1) || X <- tuple_to_list(T)]);
bare([{M, F, _, L} | _] = Stack, _) when is_atom(M), is_atom(F), is_list(L) -> stack(Stack);
bare(Other, _) -> Other.

%% The text without the values of secret settings, the user and password of an address (also of one that can't be parsed,
%% or has no scheme), the secrets in its query (/reset?token=), and the values of `password=` and the like
secrets(Text0) ->
    Text1 = 'lyn@redact':forget(utf8(Text0), known()),
    Text2 = 'lyn@redact':queries(addresses(Text1)),
    re:replace(Text2,
               <<"\\b(password|passwd|pwd)(\"?(?:>>)?\\s*=>?\\s*|\"?(?:>>)?\\s*[,:]\\s*(?=<<\"|\"))"
                 "(?:<<\"[^\"]*\"?(?:/utf8)?(?:>>)?|\"[^\"]*\"?|'[^']*'?|[^\\s;,&)}\\]]+)">>,
               <<"\\1\\2", (?MASK)/binary>>, [global, caseless, {return, binary}]).

%% The secrets this app was given: those of .env (and of env.set_var) by their names, and Lyn's own settings. The path of
%% a folder that is there is none: the app's own is in every message that names a file.
known() ->
    Names = lists:usort(?OWN ++ 'lyn@env':file_keys() ++ 'lyn@env':set_keys()),
    [V || K <- Names, secret_name(K), V <- ['lyn@env':get(K, <<>>)], byte_size(V) >= ?MIN_SECRET, not folder(V)].

folder(<<$/, _/binary>> = Path) -> filelib:is_dir(Path);
folder(_) -> false.

%% (the shell's own are paths)
secret_name(Name) when Name =:= <<"PWD">>; Name =:= <<"OLDPWD">>; Name =:= <<"SSH_AUTH_SOCK">> -> false;
secret_name(Name) ->
    'lyn@redact':is_sensitive(Name)
        orelse re:run(Name, <<"(?:^|_)(?:KEY|SALT|PASS|PW|AUTH|PRIVATE|SIGNATURE)(?:_|$)">>, [caseless, {capture, none}]) =:= match.

%% From the start of the user to the last `@` of a word: S3cr/et@1 is a password that somebody has.
%% (By hand: a pattern would try every `:` of a long word against every `@`.)
addresses(Text) ->
    case binary:match(Text, <<"@">>) of
        nomatch -> Text;
        _ -> iolist_to_binary([address(W) || W <- re:split(Text, <<"(\\s+)">>, [unicode])])
    end.

%% Only addresses with a scheme, a user and a password: for texts that aren't messages, such as headers and pages, where
%% `mailto:ann@x.example` and `https://x.example/@ann` stay
urls(Text) ->
    case binary:match(Text, <<"://">>) =/= nomatch andalso binary:match(Text, <<"@">>) =/= nomatch of
        false -> Text;
        true -> iolist_to_binary([url(W) || W <- re:split(Text, <<"([\\s\"'<>]+)">>)])
    end.

url(Word) ->
    case {binary:match(Word, <<"://">>), binary:matches(Word, <<"@">>)} of
        {{S, 3}, [_ | _] = Ats} ->
            {At, 1} = lists:last(Ats),
            case At > S andalso binary:match(Word, <<":">>, [{scope, {S + 3, max(0, At - S - 3)}}]) =/= nomatch of
                true -> <<(binary:part(Word, 0, S + 3))/binary, (?MASK)/binary, (binary:part(Word, At, byte_size(Word) - At))/binary>>;
                false -> Word
            end;
        _ -> Word
    end.

address(Word) ->
    case binary:matches(Word, <<"@">>) of
        [] -> Word;
        Ats ->
            {Last, 1} = lists:last(Ats),
            <<Before:Last/binary, Rest/binary>> = Word,
            {First, 1} = hd(Ats),
            case user_start(Before, First) of
                none -> Word;
                At -> <<(binary:part(Before, 0, At))/binary, (?MASK)/binary, Rest/binary>>
            end
    end.

%% Where the user and password start: after `scheme://`, or after what can't be a user's name before the first `:`
user_start(Before, FirstAt) ->
    Scheme = case re:run(Before, <<"[a-z][a-z0-9+.-]*://">>, [caseless, {capture, first, index}]) of
        {match, [{S, L}]} -> {S, S + L};
        nomatch -> none
    end,
    Plain = plain_colon(Before, 0),
    case {Scheme, Plain} of
        {none, none} -> none;
        {none, P} -> name_start(Before, P);
        %% (`a:b@one,redis://c:d@two`: both)
        {{S1, _}, P} when is_integer(P), P < S1, FirstAt < S1 -> name_start(Before, P);
        {{_, E}, _} -> E
    end.

%% The first `:` with something after it: not `::`, and not those of {"id":7,"to":"ann@x.example"}
plain_colon(Text, From) when From >= byte_size(Text) -> none;
plain_colon(Text, From) ->
    case binary:match(Text, <<":">>, [{scope, {From, byte_size(Text) - From}}]) of
        nomatch -> none;
        {At, 1} when At + 1 =:= byte_size(Text) -> none;
        {At, 1} ->
            case {At > 0 andalso binary:at(Text, At - 1) =:= $", binary:at(Text, At + 1)} of
                {_, $:} -> plain_colon(Text, At + 2);
                {true, C} when C =:= $"; C =:= ${; C =:= $[ -> plain_colon(Text, At + 1);
                {true, _} ->
                    Next = binary:part(Text, At + 1, min(40, byte_size(Text) - At - 1)),
                    case re:run(Next, <<"^(?:-?[0-9][0-9.eE+-]*|true|false|null)[,}\\]]">>, [{capture, none}]) of
                        match -> plain_colon(Text, At + 1);
                        nomatch -> At
                    end;
                _ -> At
            end
    end.

name_start(Text, At) ->
    case binary:matches(binary:part(Text, 0, At), [<<C>> || C <- "\"'`(<[{=,;:"]) of
        [] -> 0;
        Found -> {S, L} = lists:last(Found), S + L
    end.

%% The start of a text: valid UTF-8, at most this many bytes of it, then … when there was more (`true`). The rest is
%% never looked at, so a mail of many megabytes costs no more than what is kept of it.
start(Text, Limit) ->
    %% (a character that is cut off there is behind the limit)
    Head = head(Text, Limit + 4),
    case byte_size(Text) > Limit orelse byte_size(Head) > Limit of
        true -> {<<(lyn_beam_ffi:cut(Head, Limit))/binary, "…"/utf8>>, true};
        false -> {Head, false}
    end.

%% (copied: a part of a large text would keep all of it in memory)
head(Text, Limit) -> utf8(binary:copy(binary:part(Text, 0, min(byte_size(Text), Limit)))).

%% At most this many characters of a UTF-8 text, then … when there was more
cut(Text, Chars) -> cut(Text, Chars, <<"…"/utf8>>).

cut(Text, Chars, _) when byte_size(Text) =< Chars -> Text;
cut(Text, Chars, Mark) ->
    case characters(Text, Chars, 0) of
        all -> Text;
        Bytes -> <<(binary:part(Text, 0, Bytes))/binary, Mark/binary>>
    end.

characters(Text, _, Bytes) when Bytes >= byte_size(Text) -> all;
characters(_, 0, Bytes) -> Bytes;
characters(Text, Left, Bytes) ->
    <<_:Bytes/binary, C/utf8, _/binary>> = Text,
    characters(Text, Left - 1, Bytes + byte_size(<<C/utf8>>)).

%% Bytes that aren't UTF-8 are replaced, each by the replacement character
utf8(Bin) ->
    case unicode:characters_to_binary(Bin) of
        Bin -> Bin;
        _ -> iolist_to_binary(utf8_parts(Bin, Bin, 0, 0))
    end.

%% (in one walk: unicode:characters_to_binary/1 copies the rest at every bad byte, which takes minutes for a megabyte of them)
utf8_parts(<<C/utf8, Rest/binary>>, Bin, From, Length) ->
    utf8_parts(Rest, Bin, From, Length + if C < 16#80 -> 1; C < 16#800 -> 2; C < 16#10000 -> 3; true -> 4 end);
utf8_parts(<<>>, Bin, From, Length) -> [binary:part(Bin, From, Length)];
utf8_parts(<<_, Rest/binary>> = Bad, Bin, From, Length) ->
    Good = binary:part(Bin, From, Length),
    case byte_size(Bad) < 4 andalso unicode:characters_to_binary(Bad) of
        %% (a character that is cut off at the end is one)
        {incomplete, <<>>, _} -> [Good, <<16#EF, 16#BF, 16#BD>>];
        _ -> [Good, <<16#EF, 16#BF, 16#BD>> | utf8_parts(Rest, Bin, From + Length + 1, 0)]
    end.
