%% Tells which columns the placeholders of a statement belong to: those that a value is stored in or compared with. The
%% profiler hides the values of the sensitive ones (lyn/redact). It reads the statement's words, not its grammar: a value
%% belongs to every column of its expression, on both sides of the `=` (`COALESCE(token, '') = ?`), and to all those of a
%% comparison of several (`(token, id) = (?, ?)`). Where it can't tell, it says so (`?`), and the value is treated as one
%% that could be a secret. The same reading as lyn-php's SqlPlaceholders, for SQLite.
-module(lyn_sql_columns_ffi).

-export([columns/2]).

%% Stands for a column whose name the statement doesn't tell, as in `INSERT INTO users VALUES (?, ?)`
-define(UNKNOWN, <<"?">>).
%% Longer statements aren't read (a request mustn't wait for its profile), nor those with more brackets in one another
-define(LONGEST, 200000).
-define(DEEPEST, 500).
%% An expression with more columns than this has `?` for the rest
-define(MOST, 50).
%% A longer text isn't looked at for the name of a secret
-define(LONGEST_NAME, 200).

%% An open bracket, the statement itself first. `is`: what opened it. `in`: the expression it is a part of. `source`: the
%% word before it when it is one of a query's tables. `query`: whether it is a query, whose commas end an expression.
%% `given`: the columns whose values it stands for. `into`: those that the SELECT in it is stored in. `list`, `item`: those
%% of a row's values (or their place in `later`), and which comes now. `kept`: the expression that the WHENs of
%% `CASE a WHEN ...` are compared with.
%% Of the expression that is read now: `names` (each with the number of the bracket in it that it is from; 0: its own; -1:
%% several), `places` (its placeholders), `at` (its number, if it has one), `between` (the next AND is BETWEEN's), `gives`
%% (its columns are among `given`), `tables` (as `source`), `fresh` (a SELECT can follow).
-record(b, {
    is, number, in, source, 'query', given = #{}, into, list, item = 0, kept,
    names = #{}, places = [], at, between = false, gives, tables, fresh
}).
%% `exprs`: number => {names, in, bracket, sees}; `alike`: those that are the same (a statement may have 32,766
%% placeholders); `later`: the columns that are told after the rows, `(VALUES (?, ?)) AS source (id, token)`;
%% `aliases`: NAME => the columns that it stands for (`SELECT token AS t`)
-record(s, {tokens, count, open = [], exprs = #{}, next = 0, alike = #{}, brackets = 0, later = #{}, aliases = #{}, found = []}).

%% #{number of a placeholder => its columns, and its own name if it has one}. `Given` is how many values there are: a
%% statement with another number of placeholders was misread, or is wrong, and nothing is said about any of them (`nil`).
columns(Sql, _) when byte_size(Sql) > ?LONGEST -> {error, nil};
columns(Sql, Given) ->
    try
        {Tokens, Highest, Names} = tokens(Sql, [], 0, #{}),
        Highest =:= Given orelse throw(?MODULE),
        T = list_to_tuple(Tokens),
        S = walk(1, push(statement, undefined, #s{tokens = T, count = tuple_size(T)})),
        %% (a bracket or a CASE without an end)
        length(S#s.open) =:= 1 orelse throw(?MODULE),
        Read = end_of_expression(S),
        %% (one between an INSERT's table and its values isn't read)
        length(Read#s.found) =:= length([1 || {param, _} <- Tokens]) orelse throw(?MODULE),
        {ok, result(Read, Highest, Names)}
    catch throw:?MODULE -> {error, nil}
    end.

walk(I, #s{count = N} = S) when I > N -> S;
walk(I, S) -> {Last, S1} = token(I, S), walk(Last + 1, S1).

%% ---------------------------------------------------------------------------------------------
%% Words: {word, <<"UPPER">>, <<"as written">>}, {quoted, Name}, {text, Said}, {param, Number}, and signs as they are

tokens(<<C, R/binary>>, Acc, H, Ns) when C =< $\s -> tokens(R, Acc, H, Ns);
tokens(<<"--", R/binary>>, Acc, H, Ns) -> tokens(after_the(R, <<"\n">>), Acc, H, Ns);
tokens(<<"/*", R/binary>>, Acc, H, Ns) -> tokens(after_the(R, <<"*/">>), Acc, H, Ns);
tokens(<<$', R/binary>>, Acc, H, Ns) -> {Said, Rest} = quoted(R, $', 0), tokens(Rest, [{text, Said} | Acc], H, Ns);
tokens(<<Q, R/binary>>, Acc, H, Ns) when Q =:= $"; Q =:= $` ->
    {Said, Rest} = quoted(R, Q, 0),
    tokens(Rest, [{quoted, binary:replace(Said, <<Q, Q>>, <<Q>>, [global])} | Acc], H, Ns);
tokens(<<$[, R/binary>>, Acc, H, Ns) ->
    %% A name in brackets, or an array
    case binary:match(R, <<"]">>, [{scope, {0, min(513, byte_size(R))}}]) of
        {At, 1} when At > 0 ->
            <<Name:At/binary, _, Rest/binary>> = R,
            case binary:match(Name, [<<"?">>, <<":">>, <<"'">>, <<",">>]) of
                nomatch -> tokens(Rest, [{quoted, Name} | Acc], H, Ns);
                _ -> tokens(R, [<<"[">> | Acc], H, Ns)
            end;
        _ -> tokens(R, [<<"[">> | Acc], H, Ns)
    end;
tokens(<<"::", R/binary>>, Acc, H, Ns) -> tokens(R, [<<"::">> | Acc], H, Ns);
%% (as SQLite numbers them: a `?` is one more than the highest before it, a name has the number it got first)
tokens(<<$?, R/binary>>, Acc, H, Ns) ->
    case digits(R, 0) of
        0 -> tokens(R, [{param, H + 1} | Acc], H + 1, Ns);
        N when N > 9 -> throw(?MODULE);
        N ->
            <<Digits:N/binary, Rest/binary>> = R,
            Number = binary_to_integer(Digits),
            Number =< ?LONGEST orelse throw(?MODULE),
            tokens(Rest, [{param, Number} | Acc], max(H, Number), Ns)
    end;
tokens(<<C, R/binary>>, Acc, H, Ns) when C =:= $:; C =:= $@; C =:= $$ ->
    case word(R, 0) of
        0 -> tokens(R, [<<C>> | Acc], H, Ns);
        N ->
            <<Name:N/binary, Rest/binary>> = R,
            case Ns of
                #{<<C, Name/binary>> := Number} -> tokens(Rest, [{param, Number} | Acc], H, Ns);
                _ -> tokens(Rest, [{param, H + 1} | Acc], H + 1, Ns#{<<C, Name/binary>> => H + 1})
            end
    end;
tokens(<<C, _/binary>> = Sql, Acc, H, Ns) when C >= $a, C =< $z; C >= $A, C =< $Z; C =:= $_; C >= 128 ->
    N = word(Sql, 0),
    <<Word:N/binary, Rest/binary>> = Sql,
    tokens(Rest, [{word, upper(Word), Word} | Acc], H, Ns);
tokens(<<C, _/binary>> = Sql, Acc, H, Ns) when C >= $0, C =< $9 ->
    N = number(Sql, 0),
    <<_:N/binary, Rest/binary>> = Sql,
    tokens(Rest, [number | Acc], H, Ns);
tokens(<<C, R/binary>>, Acc, H, Ns) -> tokens(R, [<<C>> | Acc], H, Ns);
tokens(<<>>, Acc, H, Ns) -> {lists:reverse(Acc), H, Ns}.

after_the(Text, End) ->
    case binary:match(Text, End) of
        {At, L} -> binary:part(Text, At + L, byte_size(Text) - At - L);
        nomatch -> <<>>
    end.

%% ('' in a text and "" in a name are the quote itself)
quoted(Text, Quote, From) ->
    case binary:match(Text, <<Quote>>, [{scope, {From, byte_size(Text) - From}}]) of
        %% (a text without an end: it began somewhere else than it looks)
        nomatch -> throw(?MODULE);
        {At, 1} ->
            case Text of
                <<_:At/binary, Quote, Quote, _/binary>> -> quoted(Text, Quote, At + 2);
                <<Said:At/binary, _, Rest/binary>> -> {Said, Rest}
            end
    end.

digits(Text, N) ->
    case Text of <<_:N/binary, C, _/binary>> when C >= $0, C =< $9 -> digits(Text, N + 1); _ -> N end.

number(Text, N) ->
    case Text of
        <<_:N/binary, C, _/binary>> when C >= $0, C =< $9; C >= $a, C =< $z; C >= $A, C =< $Z; C =:= $_; C =:= $. -> number(Text, N + 1);
        _ -> N
    end.

word(Text, N) ->
    case Text of
        <<_:N/binary, C, _/binary>> when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9; C =:= $_; C >= 128 -> word(Text, N + 1);
        <<_:N/binary, $$, _/binary>> when N > 0 -> word(Text, N + 1);
        _ -> N
    end.

upper(Word) -> << <<(if C >= $a, C =< $z -> C - 32; true -> C end)>> || <<C>> <= Word >>.

%% Words that aren't columns. Those with a value begin another expression: `any` anywhere; `query` only as a part of a
%% query, not in `EXTRACT(YEAR FROM token)`; `tables` as that, and what follows is where the rows come from.
does(W) ->
    case W of
        <<"AND">> -> any; <<"OR">> -> any; <<"WHERE">> -> any; <<"ON">> -> any; <<"HAVING">> -> any; <<"SELECT">> -> any; <<"LIMIT">> -> any;
        <<"OFFSET">> -> any; <<"FETCH">> -> any; <<"ORDER">> -> any; <<"GROUP">> -> any; <<"PARTITION">> -> any; <<"RETURNING">> -> any;
        <<"UNION">> -> any; <<"INTERSECT">> -> any; <<"EXCEPT">> -> any; <<"UPDATE">> -> any; <<"DELETE">> -> any; <<"VALUES">> -> any;
        <<"WHEN">> -> any; <<"THEN">> -> any; <<"ELSE">> -> any;
        <<"SET">> -> 'query'; <<"WINDOW">> -> 'query';
        <<"FROM">> -> tables; <<"JOIN">> -> tables; <<"USING">> -> tables; <<"WITH">> -> tables;
        _ ->
            case lists:member(W, [<<"LIKE">>, <<"IN">>, <<"BETWEEN">>, <<"IS">>, <<"REGEXP">>, <<"GLOB">>, <<"MATCH">>, <<"NOT">>, <<"NULL">>, <<"ALL">>,
                                  <<"ANY">>, <<"SOME">>, <<"DISTINCT">>, <<"AS">>, <<"TO">>, <<"BINARY">>, <<"TRUE">>, <<"FALSE">>, <<"DEFAULT">>,
                                  <<"ESCAPE">>, <<"COLLATE">>, <<"BY">>, <<"FOR">>, <<"ASC">>, <<"DESC">>, <<"ARRAY">>, <<"ROW">>, <<"RECURSIVE">>, <<"END">>]) of
                true -> nothing;
                false -> column
            end
    end.

%% Whether token I is this word or sign (not in quotes)
is(I, _, #s{count = N}) when I < 1; I > N -> false;
is(I, Text, #s{tokens = T}) ->
    case element(I, T) of
        {word, W, _} -> W =:= Text;
        Sign -> Sign =:= Text
    end.

%% ---------------------------------------------------------------------------------------------
%% Reading them. Each gives the last token that it read.

token(I, #s{tokens = T, open = [Top | Up]} = S) ->
    case element(I, T) of
        {param, N} -> {I, S#s{open = [Top#b{places = [N | Top#b.places]} | Up]}};
        {word, W, _} -> word(I, W, S);
        {quoted, _} -> {I, name(I, S)};
        %% The key of a secret in JSON: data->>'token' = ?, json_set(data, '$.token', ?)
        {text, Said} when byte_size(Said) =< ?LONGEST_NAME -> {I, sensitive(Said, S)};
        <<"(">> -> {I, push(paren, undefined, S)};
        <<"[">> -> {I, push(bracket, undefined, S)};
        %% (a bracket that ends without a beginning, a statement that ends in one: it is wrong, or was misread)
        <<")">> when Up =:= [] -> throw(?MODULE);
        <<";">> when Up =/= [] -> throw(?MODULE);
        <<")">> -> {I, pop(S)};
        <<"]">> when Top#b.is =:= bracket -> {I, pop(S)};
        <<",">> when Top#b.'query' -> #s{open = [B | Bs]} = S1 = end_of_expression(S), {I, S1#s{open = [B#b{item = B#b.item + 1} | Bs]}};
        <<";">> -> #s{open = [B | Bs]} = S1 = clause(<<>>, S), {I, S1#s{open = [B#b{into = undefined} | Bs]}};
        <<"*">> ->
            case lists:any(fun(Before) -> is(I - 1, Before, S) end, [<<".">>, <<",">>, <<"SELECT">>, <<"DISTINCT">>, <<"ALL">>]) of
                false -> {I, S};
                %% (SELECT * FROM t) = ?, and SELECT u.*, ?: how many columns come before it isn't known
                true ->
                    List = case Top#b.list of undefined -> undefined; _ -> #{} end,
                    {I, S#s{open = [Top#b{names = add(Top#b.names, ?UNKNOWN, 0), list = List} | Up]}}
            end;
        _ -> {I, S}
    end.

%% (a name before a bracket is a function's, one before a dot a table's, one after :: a type's)
name(I, #s{tokens = T, open = [Top | Up]} = S) ->
    Name = case element(I, T) of {quoted, N} -> N; {word, _, N} -> N end,
    case is(I + 1, <<"(">>, S) of
        %% (set_password(?, ?))
        true -> sensitive(Name, S);
        false ->
            case is(I + 1, <<".">>, S) orelse is(I - 1, <<"::">>, S) of
                true -> S;
                false -> (alias(I, Name, Top, S))#s{open = [Top#b{names = add(Top#b.names, Name, 0), fresh = false} | Up]}
            end
    end.

alias(I, Name, #b{'query' = true, tables = undefined, names = Names}, #s{aliases = Aliases} = S) when map_size(Names) > 0 ->
    case is(I - 1, <<"AS">>, S) of
        true ->
            Key = upper(Name),
            For = maps:fold(fun(N, _, Acc) -> add(Acc, N, 0) end, maps:get(Key, Aliases, #{}), Names),
            S#s{aliases = Aliases#{Key => For}};
        false -> S
    end;
alias(_, _, _, S) -> S.

%% A text or a function's name, when it is one of a secret
sensitive(Said, #s{open = [Top | Up]} = S) ->
    case lyn@redact:is_sensitive(valid(Said)) of
        true -> S#s{open = [Top#b{names = add(Top#b.names, Said, 0)} | Up]};
        false -> S
    end.

valid(Said) -> case unicode:characters_to_binary(Said) of B when is_binary(B) -> B; _ -> <<>> end.

word(I, W, #s{open = [Top | Up]} = S) ->
    Does = does(W),
    Is = Top#b.is,
    if
        W =:= <<"INSERT">>; W =:= <<"REPLACE">> -> insert(I, S);
        W =:= <<"CASE">> ->
            #s{open = [B | Bs]} = S1 = push('case', undefined, S),
            %% CASE a WHEN ...: what a is compared with is one expression with it
            Kept = case is(I + 1, <<"WHEN">>, S) of true -> undefined; false -> none end,
            {I, S1#s{open = [B#b{kept = Kept} | Bs]}};
        W =:= <<"END">>, Is =:= 'case' -> {I, pop(S)};
        W =:= <<"BETWEEN">> -> {I, S#s{open = [Top#b{between = true} | Up]}};
        W =:= <<"TABLE">> ->
            %% (TABLE t) = ?
            case is(I - 1, <<"(">>, S) of
                true -> {I, name(I, S#s{open = [Top#b{names = add(Top#b.names, ?UNKNOWN, 0)} | Up]})};
                false -> {I, name(I, S)}
            end;
        Does =:= column -> {I, name(I, S)};
        Does =:= nothing -> {I, S};
        W =:= <<"AND">>, Top#b.between -> {I, S#s{open = [Top#b{between = false} | Up]}};
        Is =:= 'case' andalso (W =:= <<"WHEN">> orelse W =:= <<"THEN">> orelse W =:= <<"ELSE">>) -> {I, 'when'(W, S)};
        W =:= <<"AND">>; W =:= <<"OR">> -> {I, end_of_expression(S)};
        W =:= <<"VALUES">> ->
            case is(I + 1, <<"(">>, S) orelse is(I + 1, <<"ROW">>, S) of true -> values(I, S); false -> {I, clause(W, S)} end;
        true ->
            Began = (Does =:= any orelse Top#b.'query')
                andalso not ((W =:= <<"FROM">> orelse W =:= <<"ON">>) andalso is(I - 1, <<"DISTINCT">>, S))
                andalso (W =/= <<"WITH">> orelse (map_size(Top#b.names) =:= 0 andalso Top#b.places =:= [])),
            case Began orelse (W =:= <<"WITH">> andalso Top#b.fresh) of
                true -> {I, clause(W, S)};
                false -> {I, S}
            end
    end.

%% What begins with one of a query's words
clause(W, S0) ->
    #s{open = [Top | Up]} = S = end_of_expression(S0),
    Top#b.is =:= 'case' andalso throw(?MODULE),
    Query = Top#b.'query' orelse lists:member(W, [<<"SELECT">>, <<"WITH">>, <<"UPDATE">>, <<"DELETE">>, <<"VALUES">>]),
    S#s{open = [Top#b{
        'query' = Query,
        gives = W =:= <<"SELECT">> orelse W =:= <<"VALUES">> orelse not Query,
        list = case W of <<"SELECT">> -> Top#b.into; _ -> undefined end,
        item = 0,
        tables = case does(W) of tables -> W; _ -> undefined end,
        fresh = lists:member(W, [<<"UNION">>, <<"INTERSECT">>, <<"EXCEPT">>])
    } | Up]}.

%% CASE [a] WHEN ... THEN ... ELSE ...: its value is one after THEN or ELSE, the others are only looked at
'when'(W, #s{open = [#b{kept = Kept, gives = Gives} = Top | Up]} = S) ->
    #s{open = [B | Bs]} = S1 = if
        Kept =:= undefined -> end_of_expression(S);
        W =:= <<"WHEN">>, Kept =/= none ->
            #s{open = [E | Es]} = S2 = end_of_expression(S),
            {Names, Places, At} = Kept,
            S2#s{open = [E#b{names = Names, places = Places, at = At, kept = none} | Es]};
        W =/= <<"WHEN">>, not Gives ->
            S#s{open = [Top#b{kept = {Top#b.names, Top#b.places, Top#b.at}, names = #{}, places = [], at = undefined} | Up]};
        W =/= <<"WHEN">> -> end_of_expression(S);
        true -> S
    end,
    S1#s{open = [B#b{gives = W =/= <<"WHEN">>} | Bs]}.

add(Names, Name, Bracket) ->
    case Names of
        #{Name := Bracket} -> Names;
        #{Name := _} -> Names#{Name => -1};
        _ when map_size(Names) >= ?MOST, Name =/= ?UNKNOWN -> add(Names, ?UNKNOWN, Bracket);
        _ -> Names#{Name => Bracket}
    end.

push(_, _, #s{open = Open}) when length(Open) > ?DEEPEST -> throw(?MODULE);
push(Is, List, #s{open = Open, brackets = N} = S0) ->
    {S, In, Source, Into} = case Open of
        [] -> {S0, undefined, undefined, undefined};
        [Top | Up] ->
            {At, S1} = case Top#b.at of undefined -> {S0#s.next, S0#s{next = S0#s.next + 1}}; A -> {A, S0} end,
            {S1#s{open = [Top#b{at = At} | Up]}, At,
             case Top of
                 #b{tables = T} when T =/= undefined -> T;
                 #b{'query' = true} when List =:= undefined -> undefined;
                 _ -> Top#b.source
             end,
             case Is =:= paren andalso Top#b.fresh of true -> Top#b.into; false -> undefined end}
    end,
    S#s{brackets = N + 1, open = [#b{
        is = Is, number = N + 1, in = In, source = Source, 'query' = Is =:= statement orelse List =/= undefined, into = Into, list = List,
        kept = undefined_unless_case(Is), gives = Is =:= paren orelse Is =:= bracket, fresh = Is =:= paren
    } | S#s.open]}.

%% (only a CASE keeps something: `none` elsewhere)
undefined_unless_case('case') -> undefined;
undefined_unless_case(_) -> none.

pop(S0) ->
    #s{open = [C0 | Up0]} = S1 = end_of_expression(S0),
    #s{open = [#b{given = Given, number = Number}, B | Bs]} = S = case C0#b.kept of
        {Names, Places, At} -> end_of_expression(S1#s{open = [C0#b{names = Names, places = Places, at = At, gives = false} | Up0]});
        _ -> S1
    end,
    %% LOWER(token) = ?
    All = maps:fold(fun(Name, _, Acc) -> add(Acc, Name, Number) end, B#b.names, Given),
    S#s{open = [B#b{names = All, fresh = false} | Bs]}.

end_of_expression(#s{open = [Top0 | Up]} = S) ->
    Top = case Top0#b.gives of
        true -> Top0#b{given = maps:fold(fun(Name, _, Acc) -> add(Acc, Name, 0) end, Top0#b.given, Top0#b.names)};
        _ -> Top0
    end,
    S1 = case Top of
        #b{places = [], at = undefined} -> S;
        _ -> expression(Top, S)
    end,
    S1#s{open = [Top#b{names = #{}, places = [], at = undefined, between = false, fresh = false} | Up]}.

expression(#b{source = Source, 'query' = Query, list = List} = Top, S) ->
    %% A value of a query that is one of the tables of another: where that puts it isn't followed. MERGE's USING calls its
    %% values what the table does
    Value = Source =/= undefined andalso Query andalso (List =/= undefined orelse Top#b.gives),
    %% (FROM unnest(?, ?) AS new (id, token))
    Table = Top#b.tables =/= undefined andalso Top#b.at =/= undefined,
    Names0 = case Table orelse (Value andalso (Source =/= <<"USING">> orelse (map_size(Top#b.names) =:= 0 andalso List =:= undefined))) of
        true -> (Top#b.names)#{?UNKNOWN => 0};
        false -> Top#b.names
    end,
    Names = case List of
        undefined -> Names0;
        {later, K} -> Names0#{{later, K, Top#b.item} => 0};
        _ -> Names0#{maps:get(Top#b.item, List, ?UNKNOWN) => 0}
    end,
    In = case Source =/= undefined andalso Query andalso not Value of true -> undefined; false -> Top#b.in end,
    Bracket = case map_size(Top#b.given) =:= 0 andalso Top#b.is =/= 'case' of true -> 0; false -> Top#b.number end,
    E = {Names, In, Bracket, case Value of true -> brackets; false -> all end},
    {At, S1} = case {Top#b.at, S#s.alike} of
        {undefined, #{E := A}} -> {A, S};
        {undefined, Alike} -> {S#s.next, S#s{next = S#s.next + 1, alike = Alike#{E => S#s.next}}};
        {A, _} -> {A, S}
    end,
    S1#s{exprs = (S1#s.exprs)#{At => E}, found = [{N, At} || N <- Top#b.places] ++ S1#s.found}.

%% ---------------------------------------------------------------------------------------------
%% INSERT [OR ...] INTO table [AS alias] [(columns)], then VALUES (...), (...), or SELECT ...

insert(At, S) ->
    case is(At + 1, <<"(">>, S) of
        %% Either MERGE's INSERT (columns) VALUES (...), or the function REPLACE(...)
        true ->
            case names(At + 1, S) of
                {Columns, I} ->
                    case is(I, <<"VALUES">>, S) of true -> rows(I + 1, Columns, S); false -> {At, S} end;
                none -> {At, S}
            end;
        false ->
            I0 = before_table(At + 1, S) + 1,
            I1 = schema(I0, S),
            I2 = case is(I1, <<"AS">>, S) of true -> I1 + 2; false -> I1 end,
            {Columns, I3} = case names(I2, S) of none -> {#{}, I2}; Found -> Found end,
            #s{open = [Top | Up]} = S,
            %% (WITH x AS (INSERT ...): the values are stored, whatever x is used for)
            S1 = S#s{open = [Top#b{'query' = true, source = undefined, in = undefined} | Up]},
            I = to_values(I3, S1),
            case is(I, <<"VALUES">>, S1) orelse is(I, <<"VALUE">>, S1) of
                true -> rows(I + 1, Columns, S1);
                false ->
                    #s{open = [B | Bs]} = S2 = clause(<<>>, S1),
                    {I - 1, S2#s{open = [B#b{fresh = true, into = Columns} | Bs]}}
            end
    end.

before_table(I, #s{tokens = T, count = N} = S) when I =< N ->
    case element(I, T) of
        {word, W, _} when W =:= <<"OR">>; W =:= <<"REPLACE">>; W =:= <<"IGNORE">>; W =:= <<"ROLLBACK">>; W =:= <<"ABORT">>; W =:= <<"FAIL">>; W =:= <<"INTO">> ->
            before_table(I + 1, S);
        _ -> I
    end;
before_table(I, _) -> I.

schema(I, S) -> case is(I, <<".">>, S) of true -> schema(I + 2, S); false -> I end.

to_values(I, #s{count = N}) when I > N -> I;
to_values(I, S) ->
    case is(I + 1, <<"(">>, S) orelse lists:any(fun(W) -> is(I, W, S) end, [<<"VALUES">>, <<"SELECT">>, <<"SET">>, <<"WITH">>, <<"(">>]) of
        true -> I;
        false -> to_values(I + 1, S)
    end.

%% Rows of values from token I on, for these columns (or those that will be at this place in `later`)
rows(I, Columns, S) ->
    #s{open = Open} = S1 = clause(<<"VALUES">>, S),
    row(I, Columns, length(Open), S1).

row(I0, Columns, Depth, S) ->
    I = case is(I0, <<"ROW">>, S) of true -> I0 + 1; false -> I0 end,
    case is(I, <<"(">>, S) of
        false -> {I - 1, S};
        true ->
            {End, S1} = row_values(I + 1, Depth + 1, push(row, Columns, S)),
            S2 = pop(S1),
            case is(End + 1, <<",">>, S2) of
                true -> row(End + 2, Columns, Depth, S2);
                false -> {End, S2}
            end
    end.

row_values(I, _, #s{count = N}) when I > N -> throw(?MODULE);
row_values(I, Depth, #s{open = Open} = S) ->
    case is(I, <<")">>, S) andalso length(Open) =:= Depth of
        true -> {I, S};
        false -> {Last, S1} = token(I, S), row_values(Last + 1, Depth, S1)
    end.

%% VALUES that aren't an INSERT's: `(VALUES (?, ?)) AS source (id, token)`
values(I, #s{tokens = T, open = [#b{into = Into} | _]} = S) ->
    case is(I + 3, <<")">>, S) andalso element(I + 2, T) of
        false -> values(I, Into, S);
        {param, _} -> values(I, Into, S);
        %% (one value that is no placeholder)
        _ -> {I, S}
    end.

values(I, Into, S) when Into =/= undefined -> rows(I + 1, Into, S);
values(I, _, #s{later = Later} = S) ->
    K = map_size(Later),
    {End, S1} = rows(I + 1, {later, K}, S#s{later = Later#{K => #{}}}),
    case is(End + 1, <<")">>, S1) of
        false -> {End, S1};
        true ->
            At = case is(End + 2, <<"AS">>, S1) of true -> End + 4; false -> End + 3 end,
            case names(At, S1) of
                none -> {End, S1};
                {Names, After} -> {After - 1, pop(S1#s{later = (S1#s.later)#{K => Names}})}
            end
    end.

%% The names in the bracket at I (by position, from 0), and what comes after it; `none` when it isn't a list of names
names(I, S) ->
    case is(I, <<"(">>, S) of
        true -> names(I + 1, 0, #{}, S);
        false -> none
    end.

names(I, _, Names, #s{count = N}) when I > N -> {Names, I};
names(I, Item, Names, #s{tokens = T} = S) ->
    case element(I, T) of
        <<")">> -> {Names, I + 1};
        <<",">> -> names(I + 1, Item + 1, Names, S);
        {word, _, Name} when not is_map_key(Item, Names) -> names(I + 1, Item, Names#{Item => Name}, S);
        {quoted, Name} when not is_map_key(Item, Names) -> names(I + 1, Item, Names#{Item => Name}, S);
        _ -> none
    end.

%% ---------------------------------------------------------------------------------------------

result(#s{exprs = Exprs, later = Later, aliases = Aliases, found = Found}, Highest, Named) ->
    %% (what a bracket is in has a lower number, so it is known by now)
    {_, Columns, _} = lists:foldl(fun({At, {Names, In, Bracket0, Sees}}, {Around, Cols, Alike}) ->
        {Of, Alike1} = case In of
            undefined -> {#{}, Alike};
            _ ->
                {Outer, _, _, _} = maps:get(In, Exprs),
                Bracket = case lists:member(Bracket0, maps:values(Outer)) of true -> Bracket0; false -> 0 end,
                Key = {In, Bracket, Sees},
                case Alike of
                    #{Key := Same} -> {Same, Alike};
                    _ -> New = around(maps:get(In, Around), Outer, Bracket, Sees), {New, Alike#{Key => New}}
                end
        end,
        {Around#{At => Of}, Cols#{At => told(maps:merge(Of, Names), Later, Aliases)}, Alike1}
    end, {#{}, #{}, #{}}, lists:sort(maps:to_list(Exprs))),
    %% (a number may stand in thousands of places)
    All = lists:foldl(fun({N, At}, Acc) -> maps:update_with(N, fun(Before) -> maps:merge(Before, maps:get(At, Columns)) end, maps:get(At, Columns), Acc) end,
                      #{}, lists:usort(Found)),
    Own = maps:fold(fun(<<_, Name/binary>>, N, Acc) -> maps:update_with(N, fun(M) -> M#{Name => 0} end, #{Name => 0}, Acc) end, All, Named),
    maps:from_list([{N, case Own of #{N := M} -> maps:keys(M); _ -> [?UNKNOWN] end} || N <- lists:seq(1, Highest)]).

%% The columns that an expression has from those around it: without what they have from its own bracket. In
%% `(a = ? OR token = ?)` the first value isn't the token.
around(Around, Names, Bracket, Sees) ->
    maps:fold(fun(Name, From, Acc) ->
        case (Bracket =:= 0 orelse From =/= Bracket) andalso (Sees =:= all orelse From =/= 0) of
            true -> add(Acc, Name, 0);
            false -> Acc
        end
    end, Around, Names).

%% Those that came after the rows in their place, and what the names stand for
told(Names, Later, Aliases) ->
    Said = maps:from_list([{case Name of {later, K, Item} -> maps:get(Item, maps:get(K, Later), ?UNKNOWN); _ -> Name end, 0} || Name <- maps:keys(Names)]),
    stand_for(maps:keys(Said), Said, Aliases).

stand_for(_, Said, Aliases) when map_size(Aliases) =:= 0 -> Said;
stand_for([], Said, _) -> Said;
stand_for([Name | Rest], Said, Aliases) ->
    More = maps:keys(maps:without(maps:keys(Said), maps:get(upper(Name), Aliases, #{}))),
    Now = lists:foldl(fun(N, Acc) -> add(Acc, N, 0) end, Said, More),
    stand_for([N || N <- maps:keys(Now), not is_map_key(N, Said)] ++ Rest, Now, Aliases).
