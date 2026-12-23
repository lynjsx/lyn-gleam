%% Text functions for lyn/exact: they compare bytes and count code points, where Erlang's string module compares characters
%% as people see them. (UTF-8 can be cut at a whole pattern anywhere: no sign is a part of another one.)
-module(lyn_exact_ffi).

-export([replace/3, split/2, split_once/2, contains/2, length/1, drop_start/2, first/2]).

-compile({no_auto_import, [length/1]}).

replace(Text, <<>>, _) -> Text;
replace(Text, Pattern, With) -> iolist_to_binary(lists:join(With, binary:split(Text, Pattern, [global]))).

split(Text, Separator) -> binary:split(Text, Separator, [global]).

split_once(_, <<>>) -> {error, nil};
split_once(Text, Separator) ->
    case binary:split(Text, Separator) of
        [Before, After] -> {ok, {Before, After}};
        _ -> {error, nil}
    end.

contains(_, <<>>) -> true;
contains(Text, Part) -> binary:match(Text, Part) =/= nomatch.

length(Text) -> length(Text, 0).

length(<<_/utf8, Rest/binary>>, N) -> length(Rest, N + 1);
length(<<_, Rest/binary>>, N) -> length(Rest, N + 1);
length(<<>>, N) -> N.

drop_start(Text, N) when N =< 0 -> Text;
drop_start(<<_/utf8, Rest/binary>>, N) -> drop_start(Rest, N - 1);
drop_start(<<_, Rest/binary>>, N) -> drop_start(Rest, N - 1);
drop_start(<<>>, _) -> <<>>.

first(_, N) when N =< 0 -> <<>>;
first(Text, N) ->
    Rest = drop_start(Text, N),
    binary:part(Text, 0, byte_size(Text) - byte_size(Rest)).
