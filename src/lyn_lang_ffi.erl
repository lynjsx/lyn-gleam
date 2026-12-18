%% Scanning for the .lyngl parser: each function takes the rest of the source and gives
%% what it read with what comes after it.
-module(lyn_lang_ffi).
-export([skip/1, name/1, number/1, text/1, word/1, quoted/2, arrow/1, js_number/1, fixed/2,
         line_of/2, until/2, type_text/1]).

%% Spaces and comments. The first value says whether a line ended on the way.
skip(B) -> skip(B, false).
skip(<<$\n, R/binary>>, _) -> skip(R, true);
skip(<<C, R/binary>>, N) when C =:= $\s; C =:= $\t; C =:= $\r -> skip(R, N);
skip(<<"//", R/binary>>, _) -> skip(to_line_end(R), true);
skip(<<"/*", R/binary>>, N) ->
    case binary:split(R, <<"*/">>) of
        [In, After] -> skip(After, N orelse binary:match(In, <<"\n">>) =/= nomatch);
        [_] -> {N, <<>>}
    end;
skip(B, N) -> {N, B}.

to_line_end(B) ->
    case binary:match(B, <<"\n">>) of
        {At, _} -> binary:part(B, At, byte_size(B) - At);
        nomatch -> <<>>
    end.

%% A name ("" when there is none). A leading $ is left out.
name(<<$$, R/binary>>) -> name(R);
name(<<C, _/binary>> = B) when C >= $a, C =< $z; C >= $A, C =< $Z; C =:= $_ -> take(B, 0, fun name_char/1);
name(B) -> {<<>>, B}.

name_char(C) -> (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
                (C >= $0 andalso C =< $9) orelse C =:= $_.

%% A tag's or an attribute's name.
word(B) -> take(B, 0, fun(C) -> name_char(C) orelse C =:= $- orelse C =:= $: orelse C =:= $. end).

take(B, N, Ok) ->
    case B of
        <<_:N/binary, C, _/binary>> ->
            case Ok(C) of
                true -> take(B, N + 1, Ok);
                false -> split_at(B, N)
            end;
        _ -> {B, <<>>}
    end.

split_at(B, N) ->
    <<A:N/binary, R/binary>> = B,
    {A, R}.

%% A number: {ok, {{int, I} | {float, F}, Rest}}
number(B) ->
    case re:run(B, "^(?:0[xX][0-9a-fA-F_]+|[0-9][0-9_]*(?:\\.[0-9][0-9_]*)?(?:[eE][+-]?[0-9]+)?)", [{capture, first, binary}]) of
        {match, [Raw]} ->
            {_, R} = split_at(B, byte_size(Raw)),
            T = binary:replace(Raw, <<"_">>, <<>>, [global]),
            {ok, {value_of(T), R}};
        nomatch -> {error, nil}
    end.

value_of(<<$0, X, H/binary>>) when X =:= $x; X =:= $X -> {j_int, binary_to_integer(H, 16)};
value_of(T) ->
    case binary:match(T, [<<".">>, <<"e">>, <<"E">>]) of
        nomatch -> {j_int, binary_to_integer(T)};
        _ ->
            T2 = case binary:match(T, <<".">>) of
                nomatch -> re:replace(T, "[eE]", ".0e", [{return, binary}]);
                _ -> T
            end,
            {j_float, binary_to_float(T2)}
    end.

%% Markup text, up to the next tag or expression.
text(B) ->
    case binary:match(B, [<<"<">>, <<"{">>]) of
        {At, _} -> split_at(B, At);
        nomatch -> {B, <<>>}
    end.

until(B, Mark) ->
    case binary:split(B, Mark) of
        [A, R] -> {ok, {A, R}};
        [_] -> {error, nil}
    end.

%% The string that ends with Quote (the opening one is read already).
quoted(B, <<Q>>) -> quoted(B, Q, []).
quoted(<<>>, _, _) -> {error, nil};
quoted(<<Q, R/binary>>, Q, Acc) -> {ok, {unicode:characters_to_binary(lists:reverse(Acc)), R}};
quoted(<<"\\u{", R/binary>>, Q, Acc) ->
    case re:run(R, "^([0-9a-fA-F]{1,6})\\}", [{capture, [1], binary}]) of
        {match, [H]} -> {_, R2} = split_at(R, byte_size(H) + 1), quoted(R2, Q, [codepoint(H) | Acc]);
        nomatch -> {error, nil}
    end;
quoted(<<"\\u", H:4/binary, R/binary>>, Q, Acc) ->
    case re:run(H, "^[0-9a-fA-F]{4}$") of
        nomatch -> {error, nil};
        _ ->
            Hi = binary_to_integer(H, 16),
            case R of
                <<"\\u", L:4/binary, R2/binary>> when Hi >= 16#D800, Hi =< 16#DBFF ->
                    Lo = try binary_to_integer(L, 16) catch _:_ -> 0 end,
                    case Lo >= 16#DC00 andalso Lo =< 16#DFFF of
                        true -> quoted(R2, Q, [16#10000 + ((Hi - 16#D800) bsl 10) + (Lo - 16#DC00) | Acc]);
                        false -> {error, nil}
                    end;
                _ when Hi >= 16#D800, Hi =< 16#DFFF -> {error, nil};
                _ -> quoted(R, Q, [Hi | Acc])
            end
    end;
quoted(<<$\\, C/utf8, R/binary>>, Q, Acc) ->
    X = case C of $n -> $\n; $t -> $\t; $r -> $\r; $0 -> 0; _ -> C end,
    quoted(R, Q, [X | Acc]);
quoted(<<C/utf8, R/binary>>, Q, Acc) -> quoted(R, Q, [C | Acc]);
quoted(_, _, _) -> {error, nil}.

codepoint(H) ->
    case binary_to_integer(H, 16) of
        N when N > 16#10FFFF -> 16#FFFD;
        N when N >= 16#D800, N =< 16#DFFF -> 16#FFFD;
        N -> N
    end.

%% "(a, b) =>" or "a =>": its parameters and what follows.
arrow(B) ->
    case re:run(B, "^(?:\\(\\s*((?:\\$?[A-Za-z_]\\w*\\s*,?\\s*)*)\\)|(\\$?[A-Za-z_]\\w*))\\s*=>", [{capture, all, binary}]) of
        {match, [All | Groups]} ->
            {_, R} = split_at(B, byte_size(All)),
            Names = re:split(iolist_to_binary(Groups), "[\\s,$]+", [{return, binary}, trim]),
            {ok, {[N || N <- Names, N =/= <<>>], R}};
        nomatch -> {error, nil}
    end.

%% A type as it is written: String, List(Int), json.JVal
type_text(B) ->
    case re:run(B, "^[A-Za-z_][\\w.]*(\\((?:[^()]|(?1))*\\))?", [{capture, first, binary}]) of
        {match, [T]} -> {_, R} = split_at(B, byte_size(T)), {ok, {T, R}};
        nomatch -> {error, nil}
    end.

%% The line of the place that has Left bytes after it.
line_of(Src, Left) ->
    N = max(0, byte_size(Src) - Left),
    length(binary:matches(binary:part(Src, 0, min(N, byte_size(Src))), <<"\n">>)) + 1.

%% A number as JavaScript writes it.
js_number(F) when F == 0 -> <<"0">>;
js_number(F) ->
    A = abs(F),
    Sign = case F < 0 of true -> <<"-">>; false -> <<>> end,
    S = float_to_binary(A, [short]),
    {M, E} = case binary:split(S, <<"e">>) of
        [M0, E0] -> {M0, binary_to_integer(E0)};
        [M0] -> {M0, 0}
    end,
    {I, D} = case binary:split(M, <<".">>) of
        [I0, <<"0">>] -> {I0, <<>>};
        [I0, D0] -> {I0, D0};
        [I0] -> {I0, <<>>}
    end,
    Raw = <<I/binary, D/binary>>,
    Lead = re:replace(Raw, "^0+", "", [{return, binary}]),
    Point = byte_size(I) + E - (byte_size(Raw) - byte_size(Lead)),
    Digits = re:replace(Lead, "0+$", "", [{return, binary}]),
    Len = byte_size(Digits),
    Body = if
        Point > 21; Point =< -6 ->
            <<H:1/binary, T/binary>> = Digits,
            P = Point - 1,
            Frac = case T of <<>> -> <<>>; _ -> <<".", T/binary>> end,
            ES = case P < 0 of true -> <<"-">>; false -> <<"+">> end,
            <<H/binary, Frac/binary, "e", ES/binary, (integer_to_binary(abs(P)))/binary>>;
        Point =< 0 -> <<"0.", (binary:copy(<<"0">>, -Point))/binary, Digits/binary>>;
        Point >= Len -> <<Digits/binary, (binary:copy(<<"0">>, Point - Len))/binary>>;
        true -> <<X:Point/binary, Y/binary>> = Digits, <<X/binary, ".", Y/binary>>
    end,
    <<Sign/binary, Body/binary>>.

fixed(F, N) -> float_to_binary(float(F), [{decimals, max(0, min(N, 50))}]).
